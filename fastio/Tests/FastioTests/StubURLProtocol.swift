import Foundation

/// Deterministic HTTP stub for attack tests. Installed globally with
/// `URLProtocol.registerClass`, so no product session seam is needed.
final class StubURLProtocol: URLProtocol {
    struct Reply {
        var status: Int = 200
        var headers: [String: String] = [:]
        var body = Data()
        /// When set, only this many body bytes are delivered before the
        /// connection drops.
        var dropAfter: Int?
        /// Seconds to wait before responding (exercises pause/timeout paths).
        var stall: TimeInterval = 0
    }

    nonisolated(unsafe) static var handler: ((URLRequest) -> Reply)?
    nonisolated(unsafe) static var requests: [URLRequest] = []

    static func install(_ handler: @escaping (URLRequest) -> Reply) {
        requests = []
        self.handler = handler
        URLProtocol.registerClass(StubURLProtocol.self)
    }

    static func uninstall() {
        handler = nil
        URLProtocol.unregisterClass(StubURLProtocol.self)
    }

    override class func canInit(with request: URLRequest) -> Bool { handler != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        Self.requests.append(request)
        let reply = handler(request)
        if reply.stall > 0 { Thread.sleep(forTimeInterval: reply.stall) }
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                headerFields: reply.headers
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let limit = reply.dropAfter, limit < reply.body.count {
            client?.urlProtocol(self, didLoad: reply.body.prefix(limit))
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
