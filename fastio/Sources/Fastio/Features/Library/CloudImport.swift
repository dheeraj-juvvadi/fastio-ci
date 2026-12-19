import Foundation
import Darwin
import CryptoKit

/// The only way to build an add request is to stage a validated, bounded
/// in-memory candidate. A pasted file path never grants permission to read it.
struct CloudImport: Identifiable, Sendable {
    enum Payload: Sendable {
        case magnet(String), torrent(Data), nzb(Data), nzbLink(String), web(String)
    }
    enum Issue: String, Error, Sendable {
        case invalid = "Use a magnet or a public HTTP or HTTPS link."
        case magnet = "This magnet has no valid torrent identifier."
        case file = "Choose a regular .torrent or .nzb file."
        case torrentLink = "Choose the .torrent file itself or paste its magnet."
        case unreadable = "Couldn’t read this file. Choose it again."
        case malformed = "The file contents don’t match its extension."
        case large = "Choose files up to 8 MiB each, 16 MiB in total."
        case tooMany = "Review up to 12 items at a time."
        case duplicate = "This item is already on the list."
        case privateLink = "Remove credentials or private addresses from the link."
    }

    static let maxBytes = 8 * 1_024 * 1_024
    static let maxEntries = 12
    static let maxTextBytes = 16_384
    let id: String
    let title: String
    let payload: Payload
    var byteCount: Int {
        switch payload {
        case .torrent(let bytes), .nzb(let bytes): return bytes.count
        default: return 0
        }
    }
    var label: String {
        switch payload {
        case .magnet: return "Magnet"
        case .torrent: return "Torrent file"
        case .nzb: return "NZB file"
        case .nzbLink: return "NZB link"
        case .web: return "Web download"
        }
    }

    /// Distinguish same-host links in a batch, without exposing the query,
    /// credentials, or private parent directories in the confirmation list.
    var previewTitle: String {
        switch payload {
        case .nzbLink(let raw), .web(let raw):
            guard let url = URL(string: raw), !url.pathExtension.isEmpty,
                  !url.lastPathComponent.isEmpty else { return title }
            return title + " · " + DownloadFormat.sanitized(url.lastPathComponent)
        default: return title
        }
    }

    private init(id: String, title: String, payload: Payload) {
        self.id = id
        self.title = title
        self.payload = payload
    }

    static func parse(_ input: String) throws -> Self {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= maxTextBytes, !text.contains("\\"),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.union(.whitespaces).contains($0) }),
              let decoded = text.removingPercentEncoding, !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased() else { throw Issue.invalid }
        if scheme == "magnet" {
            guard text.lowercased().hasPrefix("magnet:?"), let query = parts.queryItems else { throw Issue.magnet }
            let ids = query.filter { $0.name.lowercased() == "xt" }.compactMap { $0.value?.lowercased() }
            let valid = ids.filter { value in
                let hash = value.split(separator: ":").last ?? ""
                let hex = hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                if value == "urn:btih:" + String(hash) {
                    return hash.count == 40 && hex || hash.count == 32 &&
                        hash.utf8.allSatisfy { (97...122).contains($0) || (50...55).contains($0) }
                }
                return value == "urn:btmh:" + String(hash) && hash.hasPrefix("1220") && hash.count == 68 && hex
            }
            guard let id = valid.first, valid.count == ids.count,
                  Set(valid.filter { $0.hasPrefix("urn:btih:") }).count <= 1,
                  Set(valid.filter { $0.hasPrefix("urn:btmh:") }).count <= 1 else { throw Issue.magnet }
            let name = query.first { $0.name.lowercased() == "dn" }?.value
            let title = name.map(DownloadFormat.sanitized) ?? "Magnet · \(id.suffix(8))"
            return Self(id: id, title: title, payload: .magnet(text))
        }
        guard ["http", "https"].contains(scheme), let host = parts.host?.lowercased(),
              parts.url != nil else { throw Issue.invalid }
        // Send only to TorBox. Never resolve, fetch, or preview an input URL
        // on this Mac. Avoid forwarding credential-bearing and local URLs.
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let privateFields = ["key", "token", "apikey", "access_token", "auth", "authorization", "password",
                             "api_key", "passkey", "secret", "signature", "x-amz-signature", "x-goog-signature"]
        let suffix = String(labels.last ?? "")
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty && $0.count <= 63 }),
              suffix.count >= 2, suffix.allSatisfy(\.isLetter),
              !["localhost", "local", "internal", "home", "arpa", "lan", "onion"].contains(suffix),
              !host.contains(":"), !host.contains("%"), parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == (scheme == "https" ? 443 : 80),
              parts.fragment == nil, parts.queryItems?.contains(where: { privateFields.contains($0.name.lowercased()) }) != true
        else { throw Issue.privateLink }
        let ext = (parts.path as NSString).pathExtension.lowercased()
        guard ext != "torrent" else { throw Issue.torrentLink }
        let digest = Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
        return Self(id: digest, title: host, payload: ext == "nzb" ? .nzbLink(text) : .web(text))
    }

    /// Used only for explicit file-picker selections and file URL drops.
    /// Keep the open descriptor pinned and read at most the accepted size.
    static func file(_ url: URL) throws -> Self {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              ["torrent", "nzb"].contains(url.pathExtension.lowercased()) else { throw Issue.file }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw Issue.unreadable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw Issue.file }
        guard info.st_size <= Self.maxBytes else { throw Issue.large }
        guard let data = try file.read(upToCount: maxBytes + 1), data.count == info.st_size else { throw Issue.unreadable }
        return try Self.file(named: url.lastPathComponent, data: data)
    }

    static func file(named name: String, data: Data) throws -> Self {
        guard data.count <= maxBytes else { throw Issue.large }
        guard !data.isEmpty else { throw Issue.malformed }
        let payload: Payload
        switch (name as NSString).pathExtension.lowercased() {
        case "torrent":
            var check = TorrentStructure(bytes: Array(data))
            guard check.validate() else { throw Issue.malformed }
            payload = .torrent(data)
        case "nzb":
            guard NZBStructure.validate(data) else { throw Issue.malformed }
            payload = .nzb(data)
        default: throw Issue.file
        }
        let digest = Data(SHA256.hash(data: data)).base64EncodedString()
        return Self(id: digest, title: DownloadFormat.sanitized((name as NSString).lastPathComponent), payload: payload)
    }
}

struct CloudImportBatch: Sendable {
    private(set) var entries: [CloudImport] = []
    private(set) var issues: [CloudImport.Issue] = []
    private(set) var bytes = 0

    mutating func add(_ entry: CloudImport) {
        guard entries.count < CloudImport.maxEntries else { report(.tooMany); return }
        guard !entries.contains(where: { $0.id == entry.id }) else { report(.duplicate); return }
        guard entry.byteCount <= 2 * CloudImport.maxBytes - bytes else { report(.large); return }
        entries.append(entry)
        bytes += entry.byteCount
    }

    mutating func report(_ issue: CloudImport.Issue) {
        if !issues.contains(issue) { issues.append(issue) }
    }

    mutating func remove(_ id: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        bytes -= entries.remove(at: index).byteCount
    }

    mutating func add(text: String) {
        guard text.utf8.count <= CloudImport.maxEntries * CloudImport.maxTextBytes else { report(.tooMany); return }
        let lines = text.split(maxSplits: CloudImport.maxEntries, whereSeparator: \.isNewline)
        guard !lines.isEmpty else { report(.invalid); return }
        guard lines.count <= CloudImport.maxEntries else { report(.tooMany); return }
        for line in lines {
            do { add(try CloudImport.parse(String(line))) }
            catch { report(error as? CloudImport.Issue ?? .invalid) }
        }
    }
}

/// Bounded bencode walk. Do not trust an extension, unpack a payload, follow
/// a path from a torrent, or copy arbitrarily large strings into the preview.
private struct TorrentStructure {
    let bytes: [UInt8]
    var index = 0
    var nodes = 0
    var current: UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func validate() -> Bool {
        guard current == 100 else { return false }
        index += 1
        var info = false
        while current != 101 {
            guard let key = string() else { return false }
            if key.elementsEqual("info".utf8) {
                guard !info, metadata() else { return false }
                info = true
            } else if !skip(depth: 1) { return false }
        }
        return info && index == bytes.count - 1
    }

    mutating func metadata() -> Bool {
        guard current == 100 else { return false }
        index += 1
        var hasName = false, hasContent = false, hasLayout = false
        while current != 101 {
            guard let key = string() else { return false }
            if key.elementsEqual("name".utf8) || key.elementsEqual("name.utf-8".utf8) {
                guard let name = string(), !name.isEmpty else { return false }
                hasName = true
            } else {
                if key.elementsEqual("length".utf8) && current == 105 || key.elementsEqual("files".utf8) && current == 108 {
                    hasContent = true
                }
                if key.elementsEqual("pieces".utf8) {
                    guard let pieces = string(), pieces.count.isMultiple(of: 20) else { return false }
                    hasLayout = true
                    continue
                }
                if key.elementsEqual("file tree".utf8) && current == 100 { hasContent = true; hasLayout = true }
                guard skip(depth: 2) else { return false }
            }
        }
        index += 1
        return hasName && hasContent && hasLayout
    }

    mutating func string() -> ArraySlice<UInt8>? {
        let start = index
        var length = 0
        while let b = current, (48...57).contains(b) {
            guard length <= bytes.count, index - start < 8 else { return nil }
            length = length * 10 + Int(b - 48)
            index += 1
        }
        guard index > start, current == 58 else { return nil }
        index += 1
        guard length <= bytes.count - index else { return nil }
        let data = bytes[index..<(index + length)]
        index += length
        return data
    }

    mutating func skip(depth: Int) -> Bool {
        nodes += 1
        guard depth < 64, nodes < 500_000, let byte = current else { return false }
        switch byte {
        case 100, 108:
            index += 1
            while current != 101 {
                if byte == 100 && string() == nil { return false }
                guard skip(depth: depth + 1) else { return false }
            }
            index += 1
            return true
        case 105:
            index += 1
            if current == 45 { index += 1 }
            let start = index
            while let ch = current, (48...57).contains(ch) { index += 1 }
            guard index > start, index - start <= 20, current == 101 else { return false }
            index += 1
            return true
        default:
            return string() != nil
        }
    }
}

private final class NZBStructure: NSObject, XMLParserDelegate {
    private var stack: [String] = []
    private var hasSegment = false

    static func validate(_ data: Data) -> Bool {
        guard !data.contains(0), let text = String(data: data, encoding: .utf8),
              text.range(of: "<!ENTITY", options: .caseInsensitive) == nil else { return false }
        let parser = XMLParser(data: data)
        let delegate = NZBStructure()
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        return parser.parse() && delegate.hasSegment && delegate.stack.isEmpty
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        guard stack.count < 32, !stack.isEmpty || element == "nzb" else { parser.abortParsing(); return }
        if element == "segment", stack == ["nzb", "file", "segments"] { hasSegment = true }
        stack.append(element)
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        guard stack.popLast() == element else { parser.abortParsing(); return }
    }
}
