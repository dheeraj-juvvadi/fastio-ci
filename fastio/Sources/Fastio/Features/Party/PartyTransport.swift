import Foundation

/// A fixed endpoint/session: never retries a mutation against a fallback server.
struct PartyTransport {
    let baseURL: URL
    let publishableKey: String
    var session: URLSession = .shared

    func call(_ name: String, params: [String: Any], token: String) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent("rest/v1/rpc/" + name))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: params)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PartyFailure(code: "response") }
        guard (200..<300).contains(http.statusCode) else {
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String
            if code == "PGRST202" { throw PartyFailure(code: "PGRST202") }
            if http.statusCode == 404 { throw PartyFailure(code: "unavailable") }
            if http.statusCode == 401 || http.statusCode == 403 { throw PartyFailure(code: "auth") }
            if http.statusCode == 429 { throw PartyFailure(code: "rate_limited") }
            throw PartyFailure(code: "network")
        }
        return data
    }
}
