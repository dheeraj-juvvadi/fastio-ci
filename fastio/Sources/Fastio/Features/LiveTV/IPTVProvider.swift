import Foundation
import CryptoKit
import os
import zlib

enum IPTVKind: String, CaseIterable, Codable { case playlist = "M3U playlist", xtream = "Xtream" }

struct IPTVSource: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var kind: IPTVKind
}

/// Stored only in the current profile's credential vault.
struct IPTVConnection: Codable, Equatable, Sendable {
    var address = ""
    var username = ""
    var password = ""
    var guide = ""

    static func webURL(_ raw: String, relativeTo base: URL? = nil) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let url = URL(string: text, relativeTo: base)?.absoluteURL,
              let host = url.host, !host.isEmpty, ["http","https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    func validate(for kind: IPTVKind) throws -> URL {
        guard let url = Self.webURL(address) else { throw IPTVError.address }
        guard guide.isEmpty || Self.webURL(guide) != nil else { throw IPTVError.guideAddress }
        if kind == .xtream {
            guard url.query == nil, url.fragment == nil, !username.isEmpty, !password.isEmpty,
                  !username.contains(where: \.isNewline), !password.contains(where: \.isNewline) else { throw IPTVError.account }
        }
        return url
    }

    func xtreamURL(_ base: URL, path: String, action: String? = nil) throws -> URL {
        guard var parts = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else { throw IPTVError.address }
        parts.queryItems = [.init(name: "username", value: username), .init(name: "password", value: password)]
        if let action { parts.queryItems?.append(.init(name: "action", value: action)) }
        // Panels parse queries as application/x-www-form-urlencoded.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let result = parts.url else { throw IPTVError.address }
        return result
    }

    func liveURL(_ base: URL, id: String) -> URL? {
        let safe = CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))
        guard let user = username.addingPercentEncoding(withAllowedCharacters: safe),
              let pass = password.addingPercentEncoding(withAllowedCharacters: safe),
              ![".",".."].contains(username), ![".",".."].contains(password),
              !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }),
              var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        c.percentEncodedPath = c.percentEncodedPath.trimmingTrailingSlash + "/live/\(user)/\(pass)/\(id).m3u8"
        return c.url
    }
}

private extension String {
    var trimmingTrailingSlash: String {
        var result = self
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }
}

struct IPTVChannel: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let group: String
    let guideID: String
    private let address: Address
    var url: URL { address.url }

    /// Only the exact bytes already checked against the strict URL decoder.
    /// Like the URL itself, for in-process use only. Never log or persist.
    var validatedArchiveSpelling: String? {
        guard case .validated(let text) = address else { return nil }
        return text
    }

    init(id: String, name: String, group: String, guideID: String, url: URL, compactAddress: Bool = false) {
        self.init(id: id, name: name, group: group, guideID: guideID,
                  address: compactAddress ? Address(validating: url) : .original(url))
    }

    init(id: String, name: String, group: String, guideID: String, archivedSpelling: String) throws {
        self.init(id: id, name: name, group: group, guideID: guideID,
                  address: try Address(restoring: archivedSpelling))
    }

    private init(id: String, name: String, group: String, guideID: String, address: Address) {
        self.id = id
        self.name = name
        self.group = group
        self.guideID = guideID
        self.address = address
    }

    /// A large playlist needs the address of every channel but only the
    /// tuned item needs URL's parsed components. Keep the exact absolute
    /// spelling in memory, including escaped path segments and query order.
    /// This storage is deliberately neither Codable nor printable.
    private enum Address: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case original(URL)
        case validated(String)

        init(validating url: URL) {
            let text = url.absoluteString
            guard url.baseURL == nil, !url.isFileURL,
                  let parsed = Self.decode(text), parsed == url,
                  parsed.absoluteString.utf8.elementsEqual(text.utf8) else {
                self = .original(url)
                return
            }
            self = .validated(text)
        }

        /// A base-free archive entry already starts with the spelling.
        /// Decode it strictly once and keep it only if it round-trips exactly.
        init(restoring text: String) throws {
            guard let url = Self.decode(text), url.relativeString.utf8.elementsEqual(text.utf8) else {
                throw IPTVError.archive
            }
            if url.baseURL == nil, !url.isFileURL, url.absoluteString.utf8.elementsEqual(text.utf8) {
                self = .validated(text)
            } else { self = .original(url) }
        }

        private static func decode(_ text: String) -> URL? {
            URL(string: text, encodingInvalidCharacters: false)
        }

        var url: URL {
            switch self {
            case .original(let url): return url
            case .validated(let text):
                // Both import and restore check this exact decoder and the
                // immutable bytes. No decoded state survives between tunes.
                return Self.decode(text)!
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            // Comparing a refreshed lineup must not reparse every address.
            if case .validated(let a) = lhs, case .validated(let b) = rhs,
               a.utf8.elementsEqual(b.utf8) { return true }
            return lhs.url == rhs.url
        }

        var description: String { "<private stream>" }
        var debugDescription: String { description }
    }
}

struct IPTVLineup {
    var channels: [IPTVChannel]
    var guideURL: URL?
    var skipped = 0
}

enum IPTVError: LocalizedError {
    case address, guideAddress, account, rejected, busy, response, tooLarge, archive, owner, storage
    var errorDescription: String? {
        switch self {
        case .address: return "Enter an HTTP or HTTPS provider address."
        case .guideAddress: return "Enter a valid XMLTV guide address or leave it blank."
        case .account: return "Enter the Xtream server base address, username and password."
        case .rejected: return "The provider rejected these connection details."
        case .busy: return "The provider is rate limiting requests. Try again later."
        case .response: return "The provider returned an invalid playlist or guide. Check the connection details."
        case .tooLarge: return "This feed exceeds the supported size limit."
        case .archive: return "The compressed feed could not be opened."
        case .owner: return "The active profile changed. Reopen Live TV."
        case .storage: return "The source could not be saved on this Mac."
        }
    }
}

struct IPTVProvider: Sendable {
    private let session: URLSession
    init(session: URLSession? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 35
        self.session = session ?? URLSession(configuration: config, delegate: SourceRedirectPolicy(), delegateQueue: nil)
    }

    func lineup(_ source: IPTVSource, connection: IPTVConnection) async throws -> IPTVLineup {
        let base = try connection.validate(for: source.kind)
        if source.kind == .playlist {
            let data = try await fetch(base)
            return try Self.parseM3U(data, base: base, guideOverride: IPTVConnection.webURL(connection.guide))
        }
        async let categories = fetch(connection.xtreamURL(base, path: "player_api.php", action: "get_live_categories"))
        async let streams = fetch(connection.xtreamURL(base, path: "player_api.php", action: "get_live_streams"))
        let (groupData, streamData) = try await (categories, streams)
        func rows(in data: Data) throws -> [[String: Any]] {
            let value = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
            if let list = value as? [[String: Any]] { return list }
            if value is NSNull || (value as? [String: Any])?.isEmpty == true { return [] }
            throw IPTVError.response
        }
        let groups = try rows(in: groupData), rows = try rows(in: streamData)
        func stringID(_ value: Any?) -> String? { value as? String ?? (value as? NSNumber)?.stringValue }
        var names: [String: String] = [:]
        for group in groups { if let key = stringID(group["category_id"]), let name = group["category_name"] as? String { names[key] = name } }
        var seen = Set<String>(), channels: [IPTVChannel] = []
        for row in rows {
            try Task.checkCancellation()
            guard let id = stringID(row["stream_id"]), let name = row["name"] as? String, !name.isEmpty,
                  let url = connection.liveURL(base, id: id), seen.insert(id).inserted else { continue }
            channels.append(.init(id: id, name: name, group: names[stringID(row["category_id"]) ?? ""] ?? "Other",
                                  guideID: row["epg_channel_id"] as? String ?? "", url: url, compactAddress: true))
        }
        let guide = try IPTVConnection.webURL(connection.guide) ?? connection.xtreamURL(base, path: "xmltv.php")
        return .init(channels: channels, guideURL: guide, skipped: rows.count - channels.count)
    }

    private static let attribute = try! NSRegularExpression(pattern: #"([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s,]+))"#)
    private static func attributes(_ line: String) -> [String: String] {
        let ns = line as NSString
        var result: [String:String] = [:]
        for match in attribute.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
            for capture in 2...4 {
                let value = match.range(at: capture)
                guard value.location != NSNotFound else { continue }
                result[ns.substring(with: match.range(at: 1)).lowercased()] = ns.substring(with: value)
                break
            }
        }
        return result
    }

    private struct Entry {
        var name = ""
        var guideID = ""
        var group = ""
    }

    /// Accept only an integer duration and space-separated, quoted ASCII
    /// attributes here. The general parser below retains the playlist's
    /// permissive rules for unusual keys, unquoted values and broken quotes.
    private static func quotedEntry(_ bytes: UnsafeBufferPointer<UInt8>) -> Entry? {
        var field = Entry()
        var i = 8 // after "#EXTINF:"
        let end = bytes.count
        if i < end, bytes[i] == 45 { i += 1 }
        let duration = i
        while i < end, bytes[i] >= 48, bytes[i] <= 57 { i += 1 }
        guard i > duration else { return nil }
        while i < end {
            let before = i
            while i < end, bytes[i] == 32 || bytes[i] == 9 { i += 1 }
            guard i < end else { return nil }
            if bytes[i] == 44 {
                i += 1
                // A non-ASCII scalar can combine with the comma. Preserve
                // the Character-based separator rule for those titles.
                if i < end {
                    guard bytes[i] < 128 else { return nil }
                    var title = String(decoding: bytes[i..<end], as: UTF8.self)
                    if bytes[i] <= 32 { title = title.trimmingCharacters(in: .whitespaces) }
                    if !title.isEmpty { field.name = title }
                }
                return field
            }
            guard i > before else { return nil }
            let key = i
            while i < end, bytes[i] != 61 {
                switch bytes[i] {
                case 45, 48...57, 65...90, 95, 97...122: i += 1
                default: return nil
                }
            }
            guard i > key, i + 1 < end else { return nil }
            let keyRange = key..<i
            let quote = bytes[i + 1]
            guard quote == 34 || quote == 39 else { return nil }
            let value = i + 2
            i = value
            while i < end, bytes[i] != quote {
                guard bytes[i] < 128 else { return nil }
                i += 1
            }
            guard i < end else { return nil }
            switch String(decoding: bytes[keyRange], as: UTF8.self).lowercased() {
            case "tvg-id": field.guideID = String(decoding: bytes[value..<i], as: UTF8.self)
            case "tvg-name": field.name = String(decoding: bytes[value..<i], as: UTF8.self)
            case "group-title": field.group = String(decoding: bytes[value..<i], as: UTF8.self)
            default: break
            }
            i += 1
        }
        return nil
    }

    private static func entry(_ line: inout String) -> Entry {
        if let fast = line.withUTF8(quotedEntry) { return fast }
        var quote: Character?
        let comma = line.firstIndex { char in
            if char == "\"" || char == "'" {
                if quote == char { quote = nil } else if quote == nil { quote = char }
            }
            return char == "," && quote == nil
        }
        let attrs = attributes(comma.map { String(line[..<$0]) } ?? line)
        let label = comma.map { String(line[line.index(after: $0)...]).trimmingCharacters(in: .whitespaces) } ?? ""
        return Entry(name: label.isEmpty ? attrs["tvg-name"] ?? "" : label,
                     guideID: attrs["tvg-id"] ?? "", group: attrs["group-title"] ?? "")
    }

    /// Scan a validated UTF-8 buffer once. The newline set is LF, VT, FF,
    /// CR (including CRLF), NEL, LINE SEPARATOR and PARAGRAPH SEPARATOR.
    private static func nextLine(_ bytes: UnsafeBufferPointer<UInt8>, cursor: inout Int) -> Range<Int> {
        let start = cursor, end = bytes.count
        while cursor < end {
            let i = cursor
            cursor += 1
            switch bytes[i] {
            case 10, 11, 12, 13:
                if bytes[i] == 13, cursor < end, bytes[cursor] == 10 { cursor += 1 }
            case 0xc2 where cursor < end && bytes[cursor] == 0x85:
                cursor += 1
            case 0xe2 where cursor + 1 < end && bytes[cursor] == 0x80 &&
                    (bytes[cursor + 1] == 0xa8 || bytes[cursor + 1] == 0xa9):
                cursor += 2
            default:
                continue
            }
            return start..<i
        }
        return start..<end
    }

    private static let hex = Array("0123456789abcdef".utf8)

    /// Preserve the existing favourite IDs without creating twelve formatted
    /// strings and a temporary array of strings for every channel.
    private static func channelID(_ value: String) -> String {
        var text = [UInt8]()
        text.reserveCapacity(24)
        for byte in SHA256.hash(data: Data(value.utf8)).prefix(12) {
            text.append(hex[Int(byte >> 4)])
            text.append(hex[Int(byte & 15)])
        }
        return String(decoding: text, as: UTF8.self)
    }

    static func parseM3U(_ data: Data, base: URL, guideOverride: URL?) throws -> IPTVLineup {
        guard var text = String(data: data, encoding: .utf8) else { throw IPTVError.response }
        return try text.withUTF8 { try parsePlaylist($0, base: base, guideOverride: guideOverride) }
    }

    private static func parsePlaylist(_ bytes: UnsafeBufferPointer<UInt8>, base: URL, guideOverride: URL?) throws -> IPTVLineup {
        var channels: [IPTVChannel] = [], guide = guideOverride, skipped = 0, seen = Set<String>()
        var header = false, pending: Entry?, extraGroup = "", needsOptions = false
        let trim = CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "\u{feff}"))
        var cursor = 0
        while cursor < bytes.count {
            try Task.checkCancellation()
            let range = nextLine(bytes, cursor: &cursor)
            guard !range.isEmpty else { continue }
            var line = String(decoding: bytes[range], as: UTF8.self)
            if !(33...126).contains(bytes[range.lowerBound]) || !(33...126).contains(bytes[range.upperBound - 1]) {
                line = line.trimmingCharacters(in: trim)
                if line.isEmpty { continue }
            }
            if !header {
                guard line.hasPrefix("#EXTM3U") else { throw IPTVError.response }
                let a = attributes(line)
                if guide == nil, let guides = a["x-tvg-url"] ?? a["url-tvg"], let first = guides.split(separator: ",").first {
                    guide = IPTVConnection.webURL(String(first), relativeTo: base)
                }
                header = true
                continue
            }
            if line.hasPrefix("#EXT-X-") { throw IPTVError.response }
            if line.hasPrefix("#EXTINF:") {
                if pending != nil { needsOptions = false; extraGroup = "" }
                pending = entry(&line)
            } else if line.hasPrefix("#EXTGRP:") { extraGroup = String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces) }
            else if line.hasPrefix("#EXTHTTP:") || line.hasPrefix("#EXTVLCOPT:") || line.hasPrefix("#KODIPROP:") { needsOptions = true }
            else if !line.hasPrefix("#") {
                defer { pending = nil; extraGroup = ""; needsOptions = false }
                guard let info = pending else { continue }
                guard !needsOptions, !line.contains("|"), let url = IPTVConnection.webURL(line, relativeTo: base) else { skipped += 1; continue }
                let path = url.path.lowercased()
                if path.contains("/movie/") || path.contains("/series/") || path.hasSuffix(".mp4") || path.hasSuffix(".mkv") {
                    skipped += 1; continue
                }
                let title = info.name
                guard !title.isEmpty else { skipped += 1; continue }
                let group = info.group.isEmpty ? (extraGroup.isEmpty ? "Other" : extraGroup) : info.group
                let guideID = info.guideID
                var id = guideID
                if id.isEmpty || seen.contains(id) {
                    id = channelID(group + "\n" + title + "\n" + url.path)
                }
                guard seen.insert(id).inserted else { continue }
                channels.append(.init(id: channelID(id), name: title, group: group, guideID: guideID,
                                      url: url, compactAddress: true))
            }
        }
        guard header else { throw IPTVError.response }
        return .init(channels: channels, guideURL: guide, skipped: skipped)
    }

    func fetch(_ url: URL) async throws -> Data {
        let limit = 32 * 1024 * 1024
        let result = try await IPTVFeedReader(limit: limit).read(url, using: session)
        try Task.checkCancellation()
        return try Self.inflateIfNeeded(result, limit: limit)
    }

    static func inflateIfNeeded(_ input: Data, limit: Int) throws -> Data {
        guard input.starts(with: [0x1f, 0x8b]) else { return input }
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw IPTVError.archive }
        defer { inflateEnd(&stream) }
        return try input.withUnsafeBytes { raw in
            stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(raw.count)
            var result = Data(), chunk = [UInt8](repeating: 0, count: 32768)
            while true {
                try Task.checkCancellation()
                let status = chunk.withUnsafeMutableBufferPointer { out in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(out.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let count = chunk.count - Int(stream.avail_out)
                guard result.count + count <= limit else { throw IPTVError.tooLarge }
                result.append(contentsOf: chunk.prefix(count))
                if status == Z_STREAM_END { return result }
                guard status == Z_OK, count > 0 || stream.avail_in > 0 else { throw IPTVError.archive }
            }
        }
    }
}

/// One reader per request, including the two concurrent Xtream requests.
/// Reject oversized responses before accepting the body or retaining a
/// chunk. XMLTV feeds otherwise require millions of async iterator calls.
private final class IPTVFeedReader: NSObject, URLSessionDataDelegate, Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<Data, Error>?
        var data = Data()
        var rejection: IPTVError?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let limit: Int

    init(limit: Int) { self.limit = limit }

    func read(_ url: URL, using session: URLSession) async throws -> Data {
        try Task.checkCancellation()
        let task = session.dataTask(with: url)
        task.delegate = self
        defer { withExtendedLifetime(self) {} }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock { $0.continuation = continuation }
                // Cancellation can complete the data task before we install
                // its continuation. Either completion may consume it once.
                if Task.isCancelled { finish(task, error: CancellationError()) }
                else { task.resume() }
            }
        } onCancel: {
            // The caller can be the main actor during navigation. It must
            // never wait for the delegate to finish copying a large chunk.
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        SourceRedirectPolicy().urlSession(session, task: task, willPerformHTTPRedirection: response,
                                          newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let allowed = state.withLock { state in
            guard state.continuation != nil else { return false }
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 401, 403: state.rejection = .rejected
            case 429: state.rejection = .busy
            case 200..<300:
                if response.expectedContentLength > Int64(limit) { state.rejection = .tooLarge }
            default: state.rejection = .response
            }
            return state.rejection == nil
        }
        completionHandler(allowed ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        let allowed = state.withLock { state in
            guard state.continuation != nil, state.rejection == nil else { return false }
            guard chunk.count <= limit - state.data.count else {
                state.rejection = .tooLarge
                return false
            }
            if state.data.isEmpty { state.data = chunk }
            else { state.data.append(chunk) }
            return true
        }
        if !allowed { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(task, error: error)
    }

    private func finish(_ task: URLSessionTask, error: Error?) {
        let completed = state.withLock { state -> (CheckedContinuation<Data, Error>, Result<Data, Error>)? in
            guard let continuation = state.continuation else { return nil }
            defer { state.continuation = nil; state.data = Data() }
            if let rejection = state.rejection { return (continuation, .failure(rejection)) }
            if let error { return (continuation, .failure(error)) }
            guard task.response is HTTPURLResponse else { return (continuation, .failure(IPTVError.response)) }
            return (continuation, .success(state.data))
        }
        if let (continuation, result) = completed { continuation.resume(with: result) }
    }
}
