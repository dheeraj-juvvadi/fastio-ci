import Foundation

/// Lossless JSON storage keeps upstream presentation and future source fields on edit/export.
public indirect enum CollectionJSON: Codable, Hashable, Sendable {
    case object([String: CollectionJSON]), array([CollectionJSON]), string(String), number(Decimal), bool(Bool), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Decimal.self) { self = .number(v) }
        else if let v = try? c.decode([String: CollectionJSON].self) { self = .object(v) }
        else { self = .array(try c.decode([CollectionJSON].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    var text: String? {
        switch self { case .string(let v): return v; case .number(let v): return NSDecimalNumber(decimal: v).stringValue; default: return nil }
    }
}

public struct CollectionSourceDefinition: Codable, Hashable, Sendable {
    var fields: [String: CollectionJSON] = [:]
    public init(from decoder: Decoder) throws { fields = try decoder.singleValueContainer().decode([String: CollectionJSON].self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(fields) }
    init(provider: String = "addon") { self["provider"] = provider }
    subscript(_ key: String) -> String {
        get { fields[key]?.text ?? "" }
        set { fields[key] = newValue.isEmpty ? nil : .string(newValue) }
    }
    var provider: String { self["provider"].isEmpty ? "addon" : self["provider"].lowercased() }
    var title: String { self["title"].isEmpty ? (self["catalogId"].isEmpty ? provider.uppercased() : self["catalogId"]) : self["title"] }
    var tmdbKind: String { self["tmdbSourceType"].isEmpty ? "DISCOVER" : self["tmdbSourceType"].uppercased() }
    var isTV: Bool { ["tv", "series"].contains(self["mediaType"].lowercased()) }
    var filters: [String: CollectionJSON] {
        get { if case .object(let value) = fields["filters"] { return value }; return [:] }
        set { fields["filters"] = .object(newValue) }
    }
    mutating func setNumber(_ key: String, _ text: String) { fields[key] = Decimal(string: text).map(CollectionJSON.number) }
    func validate() throws {
        switch provider {
        case "addon":
            guard ["addonId", "type", "catalogId"].allSatisfy({ !self[$0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { throw CollectionDefinitionError.invalid("Choose an addon catalog.") }
        case "tmdb":
            guard ["LIST", "COLLECTION", "COMPANY", "NETWORK", "DISCOVER", "PERSON", "DIRECTOR"].contains(tmdbKind) else { throw CollectionDefinitionError.invalid("Choose a TMDB source type.") }
            if tmdbKind != "DISCOVER", (Int(self["tmdbId"]) ?? 0) <= 0 { throw CollectionDefinitionError.invalid("Enter a positive TMDB ID.") }
        case "trakt":
            guard (Int64(self["traktListId"]) ?? 0) > 0 else { throw CollectionDefinitionError.invalid("Enter a positive numeric Trakt list ID.") }
        default: throw CollectionDefinitionError.invalid("Unsupported source: \(provider). Its definition is preserved.")
        }
    }
}

public struct CollectionFolderDefinition: Codable, Hashable, Identifiable, Sendable {
    var fields: [String: CollectionJSON]
    public var id: String { fields["id"]?.text ?? "" }
    var title: String {
        get { fields["title"]?.text ?? "" }
        set { fields["title"] = .string(newValue) }
    }
    var coverImageURL: String {
        get { fields["coverImageUrl"]?.text ?? "" }
        set { fields["coverImageUrl"] = newValue.isEmpty ? nil : .string(newValue) }
    }
    var backdropURL: String {
        get { fields["heroBackdropUrl"]?.text ?? "" }
        set { fields["heroBackdropUrl"] = newValue.isEmpty ? nil : .string(newValue) }
    }
    var videoURL: String {
        get { fields["heroVideoUrl"]?.text ?? "" }
        set { fields["heroVideoUrl"] = newValue.isEmpty ? nil : .string(newValue) }
    }
    var logoURL: String {
        get { fields["titleLogoUrl"]?.text ?? "" }
        set { fields["titleLogoUrl"] = newValue.isEmpty ? nil : .string(newValue) }
    }
    var focusGIFURL: String {
        get { fields["focusGifUrl"]?.text ?? "" }
        set { fields["focusGifUrl"] = newValue.isEmpty ? nil : .string(newValue) }
    }
    var focusGIFEnabled: Bool {
        get { fields["focusGifEnabled"] != .bool(false) }
        set { fields["focusGifEnabled"] = .bool(newValue) }
    }
    func focusedArtworkURL(active: Bool, reduceMotion: Bool) -> URL? {
        guard active, !reduceMotion, focusGIFEnabled else { return nil }
        return Self.artURL(focusGIFURL)
    }

    var stillArtworkURL: URL? {
        if let cover = Self.artURL(coverImageURL) { return cover }
        guard coverEmoji.isEmpty, focusGIFEnabled else { return nil }
        return Self.artURL(focusGIFURL)
    }

    private static func artURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else { return nil }
        return url
    }
    var coverEmoji: String {
        get { fields["coverEmoji"]?.text ?? "" }
        set { fields["coverEmoji"] = newValue.isEmpty ? nil : .string(newValue) }
    }
    var tileShape: String {
        get { fields["tileShape"]?.text ?? "poster" }
        set { fields["tileShape"] = .string(newValue) }
    }
    var hideTitle: Bool {
        get { fields["hideTitle"] == .bool(true) }
        set { fields["hideTitle"] = .bool(newValue) }
    }
    var sources: [CollectionSourceDefinition] {
        get {
            let primary: [CollectionJSON]
            if case .array(let value) = fields["sources"], !value.isEmpty { primary = value }
            else if case .array(let value) = fields["catalogSources"] { primary = value }
            else { primary = [] }
            return primary.compactMap { if case .object(let value) = $0 { var source = CollectionSourceDefinition(); source.fields = value; return source }; return nil }
        }
        set { fields["sources"] = .array(newValue.map { .object($0.fields) }); fields["catalogSources"] = nil }
    }
    init(title: String = "New folder") { fields = ["id": .string(UUID().uuidString), "title": .string(title)] }
    public init(from decoder: Decoder) throws { fields = try decoder.singleValueContainer().decode([String: CollectionJSON].self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(fields) }
}

enum CollectionDefinitionError: LocalizedError {
    case invalid(String)
    var errorDescription: String? { switch self { case .invalid(let message): return message } }
}
