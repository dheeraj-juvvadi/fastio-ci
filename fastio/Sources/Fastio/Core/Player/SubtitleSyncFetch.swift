import Foundation

enum SubtitleSyncError: Error, LocalizedError {
    case unavailable, unsupported, tooLarge, noReference, noMatch

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Could not read subtitle timing. You can still adjust it manually."
        case .unsupported: return "AutoSync needs an external SRT or WebVTT subtitle."
        case .tooLarge: return "The timing index exceeds the AutoSync download limit."
        case .noReference: return "No embedded subtitle timing is available. Use the delay controls."
        case .noMatch: return "No reliable constant offset found. Delay unchanged."
        }
    }
}

enum SubtitleSyncFetch {
    // Reuse connections across cue-index ranges and selected caption files.
    // Media credentials, cookies and signed URLs must stay out of disk caches.
    private static let session = makeSession()

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.httpMaximumConnectionsPerHost = 4
        config.urlCache = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }

    /// Only media spot reads inherit stream headers. An external caption can
    /// come from an unrelated addon and must never receive media credentials.
    static func request(_ url: URL, range: Range<Int64>? = nil,
                        requestHeaders: [String: String] = [:]) throws -> URLRequest {
        var request = URLRequest(url: url)
        if url.isFileURL { return request }
        guard ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else {
            throw SubtitleSyncError.unavailable
        }
        if let range {
            guard range.lowerBound >= 0, !range.isEmpty else { throw SubtitleSyncError.noReference }
            for (name, value) in DownloadStream.sanitizedHeaders(requestHeaders) {
                guard !["if-range", "proxy-authorization", "proxy-connection"].contains(name.lowercased()),
                      value.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) else { continue }
                request.setValue(value, forHTTPHeaderField: name)
            }
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    static func redirected(_ request: URLRequest, original: URLRequest) -> URLRequest? {
        guard let from = original.url, let to = request.url, to.user == nil, to.password == nil,
              from.scheme?.lowercased() == to.scheme?.lowercased(),
              from.host?.lowercased() == to.host?.lowercased(), from.port == to.port else { return nil }
        var redirected = request
        // URLSession may strip Authorization and Range when following a 302.
        for (key, value) in original.allHTTPHeaderFields ?? [:] {
            redirected.setValue(value, forHTTPHeaderField: key)
        }
        return redirected
    }

    static func read(_ url: URL, range: Range<Int64>? = nil, limit: Int,
                     requestHeaders: [String: String] = [:], dedicatedConnection: Bool = false,
                     inspectResponse: (@Sendable (HTTPURLResponse) -> Void)? = nil) async throws -> Data {
        let request = try Self.request(url, range: range, requestHeaders: requestHeaders)
        return try await read(request, range: range, limit: limit, dedicatedConnection: dedicatedConnection,
                              inspectResponse: inspectResponse)
    }

    /// Range responses must actually be partial; never consume an ignored Range's movie body.
    static func read(_ prepared: URLRequest, range: Range<Int64>?, limit: Int, dedicatedConnection: Bool = false,
                     inspectResponse: (@Sendable (HTTPURLResponse) -> Void)? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard let url = prepared.url, limit > 0, limit < Int.max else { throw SubtitleSyncError.unavailable }
        if url.isFileURL {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            if let range {
                guard range.lowerBound >= 0, !range.isEmpty else { throw SubtitleSyncError.noReference }
                try handle.seek(toOffset: UInt64(range.lowerBound))
            }
            let data = try handle.read(upToCount: range == nil ? limit + 1 : limit) ?? Data()
            guard data.count <= limit else { throw SubtitleSyncError.tooLarge }
            return data
        }
        var request = prepared
        let transport = dedicatedConnection ? makeSession() : session
        if dedicatedConnection { request.setValue("close", forHTTPHeaderField: "Connection") }
        defer { if dedicatedConnection { transport.invalidateAndCancel() } }
        let task = transport.dataTask(with: request)
        let restricted = prepared.allHTTPHeaderFields?.keys.contains {
            !["range", "accept-encoding"].contains($0.lowercased())
        } == true
        let reader = CaptionResponseReader(range: range, limit: limit, protectedRequest: restricted ? prepared : nil,
                                           inspectResponse: inspectResponse)
        task.delegate = reader
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reader.start(task, continuation: continuation)
            }
        } onCancel: { reader.cancel() }
    }
}

/// Delegate callbacks run serially on the session's delegate queue. Validate
/// the headers before accepting any body, then append whole network chunks.
private final class CaptionResponseReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let range: Range<Int64>?
    let limit: Int
    private var data = Data()
    private var failure: SubtitleSyncError?
    private var completion: CheckedContinuation<Data, Error>?
    private let lock = NSLock()
    private var active: URLSessionDataTask?
    private var cancelled = false

    func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<Data, Error>) {
        lock.lock()
        defer { lock.unlock() }
        completion = continuation
        active = task
        task.resume()
        if cancelled { task.cancel() }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        active?.cancel()
    }

    private let inspectResponse: (@Sendable (HTTPURLResponse) -> Void)?
    private let protectedRequest: URLRequest?
    init(range: Range<Int64>?, limit: Int, protectedRequest: URLRequest?,
         inspectResponse: (@Sendable (HTTPURLResponse) -> Void)?) {
        self.range = range
        self.limit = limit
        self.protectedRequest = protectedRequest
        self.inspectResponse = inspectResponse
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let protectedRequest else { completionHandler(request); return }
        completionHandler(SubtitleSyncFetch.redirected(request, original: protectedRequest))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = .unavailable
            completionHandler(.cancel)
            return
        }
        inspectResponse?(http)
        if let range {
            if http.statusCode != 206 || http.value(forHTTPHeaderField: "Content-Range")?
                .hasPrefix("bytes \(range.lowerBound)-") != true { failure = .noReference }
        } else if http.statusCode != 200 { failure = .unavailable }
        if http.expectedContentLength > Int64(limit) { failure = .tooLarge }
        completionHandler(failure == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard failure == nil else { return }
        guard chunk.count <= limit - data.count else {
            failure = .tooLarge
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        active = nil
        if let error = failure as Error? ?? error { completion?.resume(throwing: error) }
        else { completion?.resume(returning: data) }
        completion = nil
    }
}
