import Foundation

/// Stremio Desktop's local streaming service owns mDNS discovery and the Cast
/// receiver connection. Fastio only contacts its fixed loopback HTTP endpoint.
struct CastReceiver: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let type: String
}

struct CastMedia: Equatable {
    let url: URL
    let title: String
    let start: Double

    init?(stream: Stream, title: String, start: Double) {
        guard stream.siloSelection == nil, let raw = stream.url,
              stream.behaviorHints?.proxyHeaders?.request?.isEmpty != false,
              stream.behaviorHints?.proxyHeaders?.response?.isEmpty != false,
              let c = URLComponents(string: raw), ["http", "https"].contains(c.scheme?.lowercased() ?? ""),
              let host = c.host?.lowercased(), !host.isEmpty,
              !["localhost", "0.0.0.0", "::", "::1", "[::1]"].contains(host),
              !host.hasSuffix(".localhost"), !host.hasPrefix("127."),
              c.user == nil, c.password == nil, c.fragment == nil, let url = c.url else { return nil }
        self.url = url
        self.title = title
        self.start = start.isFinite ? min(max(start, 0), 31_536_000) : 0
    }
}

struct CastRemoteStatus: Decodable, Equatable, Sendable {
    var state: Int?
    var paused: Bool?
    var time: Double?
    var length: Double?
    var source: String?
    var seconds: Double { max(0, (time ?? 0) / 1000) }
    var duration: Double { max(0, (length ?? 0) / 1000) }
    var playing: Bool { state == 3 && paused != true }
    var stopped: Bool { state == 5 || state == 6 }
}

struct StremioCastBridge: Sendable {
    static let localURL = URL(string: "http://127.0.0.1:11470")!
    private let session: URLSession
    private let base: URL

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        session = URLSession(configuration: config, delegate: SourceRedirectPolicy(), delegateQueue: nil)
        base = Self.localURL
    }

    /// For a fixture service bound to the test process's loopback interface.
    init(loopbackPort: UInt16, session: URLSession) {
        base = URL(string: "http://127.0.0.1:\(loopbackPort)")!
        self.session = session
    }

    private func send<T: Decodable>(_ request: URLRequest, as: T.Type) async throws -> T {
        let (data, raw) = try await session.data(for: request)
        guard let http = raw as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= 512 * 1024 else { throw CastFailure.service }
        try Task.checkCancellation()
        return try JSONDecoder().decode(T.self, from: data)
    }

    func discover() async throws -> [CastReceiver] {
        let devices = try await send(URLRequest(url: base.appendingPathComponent("casting", isDirectory: true)), as: [CastReceiver].self)
        var ids: Set<String> = []
        return devices.filter { $0.type.lowercased() == "chromecast" && !$0.name.isEmpty &&
            Self.pathID($0.id) != nil && ids.insert($0.id).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func pathID(_ id: String) -> String? {
        guard !id.isEmpty, id.utf8.count <= 512, id != ".", id != "..",
              !id.contains("/"), !id.contains("\\"), !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        return id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~")))
    }

    enum Command {
        case load(CastMedia), status, pause, play, seek(Double), stop
    }

    func command(_ action: Command, device: CastReceiver) async throws -> CastRemoteStatus {
        guard device.type.lowercased() == "chromecast", let id = Self.pathID(device.id),
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { throw CastFailure.service }
        parts.percentEncodedPath = "/casting/\(id)/player"
        guard let url = parts.url else { throw CastFailure.service }
        let body: [String: Any]
        switch action {
        case .load(let item): body = ["source": item.url.absoluteString, "time": Int64(item.start * 1000)]
        case .status: body = [:]
        case .pause: body = ["paused": true]
        case .play: body = ["paused": false]
        case .seek(let seconds):
            guard seconds.isFinite, seconds >= 0, seconds <= 31_536_000 else { throw CastFailure.service }
            body = ["time": Int64(seconds * 1000)]
        case .stop: body = ["source": NSNull()]
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(request, as: CastRemoteStatus.self)
    }
}

enum CastFailure: Error { case service }
