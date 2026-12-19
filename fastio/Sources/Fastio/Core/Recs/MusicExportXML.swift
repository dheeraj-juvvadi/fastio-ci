import FastioRecs
import Foundation

/// A preview contains exactly the values the user can approve. No file handles,
/// library identifiers, titles or playlist records cross the parsing boundary.
struct MusicExportPreview: Equatable, Sendable {
    let signals: [MusicSignal]
    let eligible: Int

    fileprivate init(signals: [MusicSignal], eligible: Int) {
        self.signals = signals
        self.eligible = eligible
    }
}

/// Read the Tracks dictionary as a stream. Avoid materialising a property list
/// containing every song, playlist, comment and media location in the export.
final class MusicExportXML: NSObject, XMLParserDelegate {
    private typealias Issue = MusicExportIssue
    static let songLimit = 200
    static let trackLimit = 50_000
    private static let elementLimit = 2_000_000
    private static let depthLimit = 12
    private static let fieldLimit = 256

    static func decode(_ data: Data) throws -> MusicExportPreview {
        try Task.checkCancellation()
        guard data.count <= MusicExportFile.byteLimit else { throw Issue.tooLarge }
        let parser = XMLParser(data: try plistBody(data))
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        let reader = MusicExportXML()
        parser.delegate = reader
        let success = parser.parse()
        try Task.checkCancellation()
        if let issue = reader.issue { throw issue }
        guard success, parser.parserError == nil, reader.complete, reader.foundTracks else { throw Issue.invalid }
        guard !reader.songs.isEmpty else { throw Issue.empty }
        return MusicExportPreview(signals: reader.songs, eligible: reader.eligible)
    }

    /// Music and iTunes write a public plist DOCTYPE. Recognise only the two
    /// standard spellings, then strip the entire prologue before invoking XMLParser.
    /// Reject all other declarations (including internal subsets) and processing
    /// instructions. The parser sees only UTF-8 XML with no encoding override.
    private static func plistBody(_ data: Data) throws -> Data {
        guard let root = data.prefix(1_024).range(of: Data("<plist".utf8)),
              var header = String(data: data[..<root.lowerBound], encoding: .utf8) else { throw Issue.invalid }
        if header.hasPrefix("\u{FEFF}") { header.removeFirst() }
        let whitespace = CharacterSet(charactersIn: " \t\r\n")
        header = header.trimmingCharacters(in: whitespace)
        for xml in ["<?xml version=\"1.0\" encoding=\"UTF-8\"?>", "<?xml version=\"1.0\"?>"] {
            if header.prefix(xml.count).lowercased() == xml.lowercased() {
                header = String(header.dropFirst(xml.count)).trimmingCharacters(in: whitespace)
                break
            }
        }
        if !header.isEmpty {
            let suffix = "DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
            guard header == "<!DOCTYPE plist PUBLIC \"-//Apple//" + suffix ||
                  header == "<!DOCTYPE plist PUBLIC \"-//Apple Computer//" + suffix else { throw Issue.invalid }
        }
        let body = data[root.lowerBound...]
        guard !body.contains(0), body.range(of: Data("<!".utf8)) == nil,
              body.range(of: Data("<?".utf8)) == nil else { throw Issue.invalid }
        try Task.checkCancellation()
        return body
    }

    private enum Scope { case plist, library, tracks, track, dictionary, array }

    private struct Container {
        let scope: Scope
        var pending: String?
        var keys = Set<String>()
        var isDictionary: Bool { scope != .plist && scope != .array }
    }

    private struct Scalar {
        let tag: String
        let field: MusicExportTrack.Field?
        var bytes = 0
        var text = ""
    }

    private var containers = [Container]()
    private var scalar: Scalar?
    private var track: MusicExportTrack?
    private var issue: Issue?
    private var elements = 0
    private var foundLibrary = false
    private var foundTracks = false
    private var complete = false
    private var songs = [MusicSignal]()
    private var eligible = 0

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        guard !Task.isCancelled else { parser.abortParsing(); return }
        elements += 1
        guard elements <= Self.elementLimit, containers.count < Self.depthLimit else {
            return stop(parser, .tooLarge)
        }
        guard scalar == nil, !complete else { return stop(parser) }
        guard let index = containers.indices.last else {
            guard name == "plist", attributes == ["version": "1.0"] else { return stop(parser) }
            containers.append(Container(scope: .plist))
            return
        }
        guard attributes.isEmpty else { return stop(parser) }
        let scope = containers[index].scope
        let key = containers[index].pending
        if name == "key" {
            guard containers[index].isDictionary, key == nil else { return stop(parser) }
            scalar = Scalar(tag: name, field: nil)
            return
        }
        guard !containers[index].isDictionary || key != nil else { return stop(parser) }
        containers[index].pending = nil
        switch scope {
        case .plist:
            guard !foundLibrary, name == "dict" else { return stop(parser) }
            foundLibrary = true
            containers.append(Container(scope: .library))
        case .library where key == "Tracks":
            guard name == "dict" else { return stop(parser) }
            foundTracks = true
            containers.append(Container(scope: .tracks))
        case .tracks:
            guard name == "dict", let key, let id = UInt32(key), id > 0, String(id) == key else { return stop(parser) }
            track = MusicExportTrack(id: id)
            containers.append(Container(scope: .track))
        default:
            let field = scope == .track ? key.flatMap(MusicExportTrack.Field.init(rawValue:)) : nil
            switch name {
            case "dict", "array":
                guard field == nil else { return stop(parser) }
                containers.append(Container(scope: name == "dict" ? .dictionary : .array))
            case "string", "date", "integer", "real", "data", "true", "false":
                scalar = Scalar(tag: name, field: field)
            default:
                stop(parser)
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !Task.isCancelled else { parser.abortParsing(); return }
        guard let tag = scalar?.tag else {
            if !string.utf8.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 }) { stop(parser) }
            return
        }
        guard tag != "true", tag != "false" else { return stop(parser) }
        let keep = tag == "key" || scalar?.field != nil
        let limit = tag == "key" ? 256 : (keep ? 1_024 : 262_144)
        let bytes = (scalar?.bytes ?? 0) + string.utf8.count
        guard bytes <= limit else { return stop(parser, .tooLarge) }
        scalar?.bytes = bytes
        if keep { scalar?.text.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let index = containers.indices.last else { return stop(parser) }
        if let value = scalar {
            scalar = nil
            guard name == value.tag else { return stop(parser) }
            if name == "key" {
                let maxKeys = containers[index].scope == .tracks ? Self.trackLimit : Self.fieldLimit
                guard containers[index].keys.count < maxKeys else { return stop(parser, .tooLarge) }
                guard !value.text.isEmpty, containers[index].keys.insert(value.text).inserted else { return stop(parser) }
                containers[index].pending = value.text
            } else if let field = value.field {
                do { try track?.set(field, tag: name, text: value.text) }
                catch { stop(parser) }
            }
            return
        }
        let container = containers.removeLast()
        guard container.pending == nil else { return stop(parser) }
        switch container.scope {
        case .track:
            if let signal = track?.signal { include(signal) }
            track = nil
        case .plist:
            complete = true
        default:
            break
        }
    }

    private func stop(_ parser: XMLParser, _ problem: Issue = .invalid) {
        if issue == nil { issue = problem }
        parser.abortParsing()
    }

    /// Keep only the most played songs, breaking ties by recency and then
    /// encounter order. The original file can be discarded before confirmation.
    private func include(_ signal: MusicSignal) {
        eligible += 1
        var low = 0
        var high = songs.count
        while low < high {
            let middle = (low + high) / 2
            let other = songs[middle]
            let precedes = signal.plays == other.plays
                ? (signal.lastPlayed ?? .distantPast) > (other.lastPlayed ?? .distantPast)
                : signal.plays > other.plays
            if precedes { high = middle } else { low = middle + 1 }
        }
        guard low < Self.songLimit else { return }
        if songs.count == Self.songLimit { songs.removeLast() }
        songs.insert(signal, at: low)
    }
}
