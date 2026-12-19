import Foundation

// MARK: - HTTP helper
//
// Thin async wrapper used by every tracker client. Upstream routes through
// `httpRequestRaw` / Ktor with a per-request timeout; this keeps the same shape
// (method, headers, body, 20 s timeout) without adding a dependency.

public struct TrackingHTTPResponse: Sendable {
    public let status: Int
    public let body: String
    public let headers: [String: String]
    public let data: Data

    public var isSuccess: Bool { (200..<300).contains(status) }

    func checked(_ provider: String) throws -> Self {
        guard isSuccess else { throw TrackingError.http(status: status, body: "", provider: provider) }
        return self
    }

    public func json() throws -> Any {
        try JSONSerialization.jsonObject(with: data)
    }

    public func jsonObject() throws -> [String: Any] {
        guard let object = try json() as? [String: Any] else {
            throw TrackingError.invalidResponse("expected a JSON object")
        }
        return object
    }

    public func jsonArray() throws -> [[String: Any]] {
        guard let array = try json() as? [[String: Any]] else {
            throw TrackingError.invalidResponse("expected a JSON array")
        }
        return array
    }
}

enum TrackingHTTP {
    static func request(
        _ url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 20
    ) async throws -> TrackingHTTPResponse {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, http) = try await HTTP.data(for: request, kind: .tracking)
            if http.statusCode == 429 {
                let after = RetryAfterParser.seconds(from: http)
                throw TrackingError.rateLimited(retryAfter: after)
            }
            var headerMap: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let key = key as? String, let value = value as? String {
                    headerMap[key.lowercased()] = value
                }
            }
            return TrackingHTTPResponse(
                status: http.statusCode,
                body: String(data: data, encoding: .utf8) ?? "",
                headers: headerMap,
                data: data
            )
        } catch let error as TrackingError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw TrackingError.transport(error.localizedDescription)
        }
    }

    static func request(
        _ url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        json: [String: Any]? = nil,
        timeout: TimeInterval = 20
    ) async throws -> TrackingHTTPResponse {
        var body: Data?
        if let json {
            body = try JSONSerialization.data(withJSONObject: json)
            var headers = headers
            headers["Content-Type"] = "application/json"
            return try await request(url, method: method, headers: headers, body: body, timeout: timeout)
        }
        return try await request(url, method: method, headers: headers, body: nil, timeout: timeout)
    }

    static func form(_ url: URL, fields: [String: String], timeout: TimeInterval = 20) async throws -> TrackingHTTPResponse {
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        let body = Data((components.percentEncodedQuery ?? "").utf8)
        return try await request(
            url,
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: body,
            timeout: timeout
        )
    }

    static func url(_ base: String, path: String, query: [String: String] = [:]) throws -> URL {
        guard var components = URLComponents(string: base + path) else {
            throw TrackingError.invalidResponse("bad URL \(base)\(path)")
        }
        if !query.isEmpty {
            components.queryItems = (components.queryItems ?? []) + query
                .sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else {
            throw TrackingError.invalidResponse("bad URL \(base)\(path)")
        }
        return url
    }
}

// MARK: - Time helpers

enum TrackingTime {
    static func epochMs(_ date: Date = Date()) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    static func date(epochMs: Int64) -> Date {
        Date(timeIntervalSince1970: Double(epochMs) / 1000)
    }

    static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func parseISO8601(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}
