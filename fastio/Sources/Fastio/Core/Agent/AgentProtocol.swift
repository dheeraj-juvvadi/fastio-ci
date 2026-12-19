import Foundation

// MARK: - Agent control protocol, version 1
//
// One JSON object per line over a user-only Unix socket. Requests:
//   {"v":1,"id":"1","cmd":"player.seek","args":{"seconds":120}}
// Replies carry the same id and either "result" or "error":
//   {"v":1,"id":"1","ok":true,"result":{…}}
//   {"v":1,"id":"1","ok":false,"error":{"code":"denied","message":"…"}}

enum AgentProtocol {
    static let version = 1
    static let maximumRequestBytes = 64 * 1024

    static var socketURL: URL {
        StoreLocation.directory.appendingPathComponent("control", isDirectory: true).appendingPathComponent("v1.sock")
    }
}

enum AgentAccess: String, Codable, CaseIterable, Sendable {
    case off, read, control

    var title: String {
        switch self {
        case .off: "Off"
        case .read: "Read only"
        case .control: "Full control"
        }
    }
    func allows(_ needed: AgentAccess) -> Bool {
        let order: [AgentAccess] = [.off, .read, .control]
        return order.firstIndex(of: self)! >= order.firstIndex(of: needed)!
    }
}

enum AgentErrorCode: String, Sendable {
    case badRequest = "bad_request"
    case unsupportedVersion = "unsupported_version"
    case unknownCommand = "unknown_command"
    case invalidArgument = "invalid_argument"
    case denied
    case notReady = "not_ready"
    case notFound = "not_found"
    case needsSource = "needs_source"
    case noPlayer = "no_player"
    case failed
}

struct AgentError: Error, Equatable {
    let code: AgentErrorCode
    let message: String
}

struct AgentRequest {
    let id: String
    let command: String
    let args: [String: Any]

    static func parse(_ data: Data) throws -> AgentRequest {
        guard data.count <= AgentProtocol.maximumRequestBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgentError(code: .badRequest, message: "Send one JSON object per line.")
        }
        guard let version = object["v"] as? Int else {
            throw AgentError(code: .badRequest, message: "\"v\" is required.")
        }
        guard version == AgentProtocol.version else {
            throw AgentError(code: .unsupportedVersion, message: "This app speaks version \(AgentProtocol.version).")
        }
        guard let command = object["cmd"] as? String, !command.isEmpty else {
            throw AgentError(code: .badRequest, message: "\"cmd\" is required.")
        }
        if let args = object["args"], !(args is [String: Any]) {
            throw AgentError(code: .badRequest, message: "\"args\" must be an object.")
        }
        let id = (object["id"] as? String) ?? (object["id"] as? NSNumber)?.stringValue ?? ""
        return AgentRequest(id: String(id.prefix(128)), command: command, args: object["args"] as? [String: Any] ?? [:])
    }

    func string(_ name: String) throws -> String {
        guard let value = args[name] as? String,
              case let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty, trimmed.count <= 512 else {
            throw AgentError(code: .invalidArgument, message: "\"\(name)\" must be text.")
        }
        return trimmed
    }
    func optionalString(_ name: String) throws -> String? { args[name] == nil ? nil : try string(name) }
    func number(_ name: String) throws -> Double {
        // JSON true decodes as NSNumber too; it is not a number here.
        guard let value = args[name] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else {
            throw AgentError(code: .invalidArgument, message: "\"\(name)\" must be a number.")
        }
        return value.doubleValue
    }
    func optionalInt(_ name: String) throws -> Int? { args[name] == nil ? nil : Int(try number(name)) }
}

struct AgentCommandInfo {
    let name: String
    let access: AgentAccess
    let args: String
    let summary: String
}

enum AgentReply {
    static func success(id: String, _ result: [String: Any]) -> Data { encode(["v": 1, "id": id, "ok": true, "result": result]) }
    static func failure(id: String, _ error: AgentError) -> Data {
        encode(["v": 1, "id": id, "ok": false,
                "error": ["code": error.code.rawValue, "message": AgentRedactor.clean(error.message)]])
    }
    private static func encode(_ object: [String: Any]) -> Data {
        let safe = JSONSerialization.isValidJSONObject(object) ? object
            : ["v": 1, "id": "", "ok": false, "error": ["code": "failed", "message": "The reply could not be encoded."]]
        var data = (try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        data.append(0x0A)
        return data
    }
}

/// Replies are built from named fields, never from raw models. This is the
/// second line of defence for free text such as a playback failure message.
enum AgentRedactor {
    static func clean(_ text: String) -> String {
        var out = text
        for (pattern, replacement) in [
            (#"(?i)\b[a-z][a-z0-9+.-]*://[^\s"'<>]+"#, "[link removed]"),
            (#"(?i)magnet:\?[^\s"'<>]+"#, "[link removed]"),
            (#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]+"#, "$1 [removed]"),
            (#"(?i)\b(token|api[_-]?key|apikey|password|secret|authorization|signature|sig)\b(\s*[=:]\s*)[^\s&"',;]+"#, "$1$2[removed]"),
            (#"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+\.?[A-Za-z0-9_-]*"#, "[removed]"),
            (#"(?<![A-Za-z0-9])[A-Fa-f0-9]{40,}(?![A-Za-z0-9])"#, "[removed]"),
        ] { out = out.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression) }
        return String(out.prefix(400))
    }
}
