import FastioControlKit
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
    static let maximumRequestBytes = ControlCatalog.requestLimit

    static var socketURL: URL {
        StoreLocation.directory.appendingPathComponent("control", isDirectory: true).appendingPathComponent("v1.sock")
    }
}

typealias AgentAccess = ControlCatalog.Access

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
    /// A listed source, review or result is older than its lifetime. List again.
    case stale
    /// The action needs a consent the person has not given for this grant.
    case needsConsent = "needs_consent"
    case failed
}

struct AgentError: Error, Equatable {
    let code: AgentErrorCode
    let message: String
    /// The next command that usually fixes this, for models. Never user data.
    var hint: String? = nil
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
        guard let version = object["v"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID() else {
            throw AgentError(code: .badRequest, message: "\"v\" is required.")
        }
        guard version.doubleValue == Double(AgentProtocol.version) else {
            throw AgentError(code: .unsupportedVersion, message: "This app speaks version \(AgentProtocol.version).")
        }
        guard let command = object["cmd"] as? String, !command.isEmpty, command.utf8.count <= 64 else {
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
    func optionalInt(_ name: String) throws -> Int? {
        guard args[name] != nil else { return nil }
        let raw = try number(name)
        guard abs(raw) <= 9_007_199_254_740_991, let value = Int(exactly: raw) else {
            throw AgentError(code: .invalidArgument, message: "Expected an integer in range.")
        }
        return value
    }

    func bool(_ name: String) throws -> Bool {
        guard let value = args[name] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
            throw AgentError(code: .invalidArgument, message: "Expected a boolean value.")
        }
        return value.boolValue
    }
}

typealias AgentCommandInfo = ControlCatalog.Entry

enum AgentReply {
    static func success(id: String, _ result: [String: Any]) -> Data { encode(["v": 1, "id": id, "ok": true, "result": result]) }
    static func failure(id: String, _ error: AgentError) -> Data {
        var body = ["code": error.code.rawValue, "message": AgentRedactor.clean(error.message)]
        if let hint = error.hint { body["hint"] = AgentRedactor.clean(hint) }
        return encode(["v": 1, "id": id, "ok": false, "error": body])
    }
    private static func encode(_ object: [String: Any]) -> Data {
        let safe = JSONSerialization.isValidJSONObject(object) ? object
            : ["v": 1, "id": "", "ok": false, "error": ["code": "failed", "message": "The reply could not be encoded."]]
        var data = (try? JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        if data.count > ControlCatalog.responseLimit {
            data = (try? JSONSerialization.data(withJSONObject: ["v": 1, "id": object["id"] as? String ?? "",
                "ok": false, "error": ["code": "failed", "message": "Reply too large. Request a smaller page."]])) ?? Data()
        }
        data.append(0x0A)
        return data
    }
}

/// Replies are built from named fields, never from raw models. This is the
/// second line of defence for free text such as a playback failure message.
enum AgentRedactor {
    static func clean(_ text: String) -> String {
        var out = String(text.prefix(4096))
        for (pattern, replacement) in [
            (#"(?i)\b[a-z][a-z0-9+.-]*://[^\s"'<>]+"#, "[link removed]"),
            (#"(?i)magnet:\?[^\s"'<>]+"#, "[link removed]"),
            (#"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]+"#, "$1 [removed]"),
            (#"(?i)\b(token|api[_-]?key|apikey|password|secret|authorization|signature|sig)\b(\s*[=:]\s*)[^\s&"',;]+"#, "$1$2[removed]"),
            (#"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+\.?[A-Za-z0-9_-]*"#, "[removed]"),
            (#"(?<![A-Za-z0-9])[A-Fa-f0-9]{40,}(?![A-Za-z0-9])"#, "[removed]"),
            (#"(?:~|(?<![A-Za-z0-9.])/(?:Users|Volumes|private|var|tmp|Library|Applications))/[^\s"'<>]*"#, "[path removed]"),
        ] { out = out.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression) }
        return String(out.prefix(400))
    }
}
