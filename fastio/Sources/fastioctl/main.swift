import Darwin
import Foundation
import FastioControlKit

// The CLI does not read app data. Only the running app knows the active
// profile and whether a command is allowed. Discovery also works offline.
private let usage = """
fastioctl [--socket PATH] [--compact|--pretty] COMMAND [value ...] [key=value ...]
fastioctl help [COMMAND]         Command list and workflows, or one command's input schema
fastioctl schema                 Offline JSON command catalogue
fastioctl --json                 Read one {cmd,args,id?} from stdin
fastioctl session                JSON Lines, one response per request, one connection

Open Fastio > Settings > Advanced > Control from other apps on this Mac.
Start with read-only permission. Only the person in Fastio can grant control.
Bare values fill the required arguments in order: fastioctl search "North Coast".
Output is one compact JSON line when piped, pretty in a terminal.

  fastioctl context
  fastioctl search "North Coast" limit=5
  fastioctl sources.list movie/tt0133093 limit=5
  fastioctl sources.play s1.1
  fastioctl player.seek by=-10
  fastioctl theme.set target=fastio preset=ocean preview=true

Exit status 0 success, 1 declined, 2 invalid input, 3 unreachable.
Errors carry code, message and sometimes hint, the next command to run.
"""

private func guide() -> String {
    usage + "\nCommands ([control] needs full control, [costly] also needs costly consent):\n"
        + ControlCatalog.entries.map { "  " + $0.brief }.joined(separator: "\n")
        + "\n\nWorkflows:\n" + ControlCatalog.recipes.map { "  " + $0 }.joined(separator: "\n")
}

/// Close names for a mistyped command, so a model can correct itself in one step.
private func suggestions(_ word: String) -> [String] {
    func distance(_ a: [Character], _ b: [Character]) -> Int {
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var previous = row[0]
            row[0] = i + 1
            for (j, y) in b.enumerated() {
                let current = row[j + 1]
                row[j + 1] = min(row[j + 1] + 1, row[j] + 1, previous + (x == y ? 0 : 1))
                previous = current
            }
        }
        return row[b.count]
    }
    let lower = word.lowercased()
    return ControlCatalog.entries.map(\.name).filter { name in
        name.hasPrefix(lower + ".") || name.hasSuffix("." + lower) || distance(Array(lower), Array(name.lowercased())) <= 2
    }.prefix(4).map { $0 }
}
private let maxBytes = ControlCatalog.requestLimit
private var compact = false

private func printJSON(_ value: Any, to handle: FileHandle = .standardOutput) {
    let options: JSONSerialization.WritingOptions = compact ? [.sortedKeys, .withoutEscapingSlashes]
        : [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: options) else { exit(2) }
    handle.write(data + Data([10]))
}

private struct Problem: Error {
    let status: Int32
    let code: String
    let message: String
    init(_ message: String, status: Int32 = 2, code: String = "invalid_argument") {
        self.status = status
        self.code = code
        self.message = message
    }
    static func connection(_ message: String) -> Self { Problem(message, status: 3, code: "unavailable") }
    func reply(_ id: String = "") -> [String: Any] {
        ["v": 1, "id": id, "ok": false, "error": ["code": code, "message": message]]
    }
}

private final class LocalConnection {
    private let fd: Int32

    init(_ path: String) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.first == "/", path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw Problem.connection("Use an absolute socket path that fits a macOS Unix socket.")
        }
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent().path
        var endpoint = stat(), directory = stat()
        guard lstat(path, &endpoint) == 0, endpoint.st_mode & S_IFMT == S_IFSOCK,
              endpoint.st_uid == geteuid(), endpoint.st_mode & 0o077 == 0,
              lstat(folder, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
              directory.st_uid == geteuid(), directory.st_mode & 0o077 == 0 else {
            throw Problem.connection("No private socket. Open Fastio and grant access in Settings > Advanced > Control from other apps.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        guard client >= 0 else { throw Problem.connection("Could not create a local connection.") }
        var on: Int32 = 1
        var limit = timeval(tv_sec: 36, tv_usec: 0)
        var uid: uid_t = 0, gid: gid_t = 0
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(client, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &limit, size) == 0,
              setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, size) == 0,
              withUnsafePointer(to: &address, { pointer in
                  pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                      connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                  }
              }) == 0, getpeereid(client, &uid, &gid) == 0, uid == geteuid() else {
            close(client)
            throw Problem.connection("Fastio is not answering at a private socket for this user.")
        }
        fd = client
    }

    deinit { close(fd) }

    func exchange(_ data: Data, id: String) throws -> [String: Any] {
        try (data + Data([10])).withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Problem.connection("The grant ended or Fastio stopped.") }
                offset += count
            }
        }
        var reply = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw Problem.connection("No reply. Check the app state before repeating an action.") }
            let bytes = chunk.prefix(count)
            reply.append(contentsOf: bytes)
            guard reply.count <= ControlCatalog.responseLimit + 1 else { throw Problem.connection("Reply too large.") }
            if bytes.contains(10) { break }
        }
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              object["id"] as? String == id, object["v"] as? Int == 1,
              let ok = object["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID() else {
            throw Problem.connection("Fastio sent an invalid or mismatched reply.")
        }
        return object
    }
}

private func unknownCommand(_ name: String) -> Problem {
    let close = suggestions(name)
    return Problem(close.isEmpty ? "Unknown command. Try fastioctl help."
                   : "Unknown command. Did you mean " + close.joined(separator: " or ") + "?")
}

/// key=value, where key is a plain word. Anything else is a bare value.
private func isPair(_ word: String) -> Bool {
    guard let split = word.firstIndex(of: "="), split != word.startIndex else { return false }
    return word[..<split].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
}

private func parse(_ name: String, arguments: ArraySlice<String>) throws -> [String: Any] {
    guard let entry = ControlCatalog.byName[name] else { throw unknownCommand(name) }
    var args = [String: Any]()
    // Bare values fill the required arguments not given as key=value, in
    // order; the last one, when it is text, takes the remaining words.
    var pairs: [String] = [], bare: [String] = []
    for word in arguments { if isPair(word) { pairs.append(word) } else { bare.append(word) } }
    if !bare.isEmpty {
        let named = Set(pairs.map { String($0.prefix(while: { $0 != "=" })) })
        var pending = entry.parameters.filter { $0.required && !named.contains($0.key) }
        guard !pending.isEmpty else { throw Problem("\(name) takes no bare values. Accepted: \(entry.args.isEmpty ? "none" : entry.args).") }
        while !bare.isEmpty, !pending.isEmpty {
            let field = pending.removeFirst()
            let count = pending.isEmpty && field.kind == "string" ? bare.count : 1
            pairs.append(field.key + "=" + bare.prefix(count).joined(separator: " "))
            bare.removeFirst(count)
        }
        guard bare.isEmpty else { throw Problem("Too many bare values. Accepted: \(entry.args).") }
    }
    for pair in pairs {
        guard let split = pair.firstIndex(of: "="), split != pair.startIndex else { throw Problem("Expected key=value.") }
        let key = String(pair[..<split])
        let raw = String(pair[pair.index(after: split)...])
        guard let field = entry.parameters.first(where: { $0.key == key }), args[key] == nil else {
            throw Problem("Unknown or repeated argument \(key). Accepted: \(entry.args.isEmpty ? "none" : entry.args).")
        }
        switch field.kind {
        case "string": args[key] = raw
        case "array" where !raw.hasPrefix("["):
            args[key] = raw.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        default:
            guard let value = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed) else {
                throw Problem("Invalid \(field.kind) for \(key).")
            }
            args[key] = value
        }
    }
    return ["cmd": name, "args": args]
}

private func run() throws -> Int32 {
    var args = ArraySlice(CommandLine.arguments.dropFirst())
    var path = ProcessInfo.processInfo.environment["FASTIO_CONTROL_SOCKET"]
        ?? NSHomeDirectory() + "/Library/Application Support/fastio/control/v1.sock"
    // Agents read pipes: one compact line costs fewer tokens and parses the same.
    compact = isatty(STDOUT_FILENO) == 0 && ProcessInfo.processInfo.environment["FASTIOCTL_PRETTY"] != "1"
    while let word = args.first, ["--compact", "--pretty", "--socket"].contains(word) {
        args.removeFirst()
        if word == "--compact" { compact = true }
        else if word == "--pretty" { compact = false }
        else {
            guard let value = args.popFirst() else { throw Problem("--socket requires a path.") }
            path = value
        }
    }
    guard let word = args.popFirst() else { print(usage); return 2 }
    if ["--help", "-h", "help", "schema", "--schema"].contains(word) {
        if let name = args.first {
            guard args.count == 1 else { throw Problem("Name one command.") }
            guard let entry = ControlCatalog.byName[name] else { throw unknownCommand(name) }
            printJSON(entry.manifest)
        } else if word.hasSuffix("schema") {
            printJSON(["protocol": 1, "commands": ControlCatalog.entries.map(\.manifest), "recipes": ControlCatalog.recipes,
                       "limits": ["requestBytes": maxBytes, "sessionRequests": 128]])
        } else { print(guide()) }
        return 0
    }
    var connection: LocalConnection?
    func send(_ object: [String: Any], id: String) throws -> Bool {
        guard id.utf8.count <= 128, !id.isEmpty, !id.unicodeScalars.contains(where: { $0.value < 32 }),
              let name = object["cmd"] as? String,
              object.keys.allSatisfy({ ["id", "v", "cmd", "args"].contains($0) }),
              object["v"] == nil || (object["v"] as? Int == 1 && (object["v"] as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() } == true),
              let values = (object["args"] ?? [String: Any]()) as? [String: Any] else {
            throw Problem("Expected a known cmd, an optional object of args and an optional short string id.")
        }
        guard let entry = ControlCatalog.byName[name] else { throw unknownCommand(name) }
        if let error = entry.problem(values) { throw Problem(error) }
        let data = try JSONSerialization.data(withJSONObject: ["v": 1, "cmd": name, "id": id, "args": values])
        guard data.count <= maxBytes else { throw Problem("Request too large.") }
        if connection == nil { connection = try LocalConnection(path) }
        let result = try connection!.exchange(data, id: id)
        printJSON(result)
        return result["ok"] as? Bool == true
    }
    guard word == "--json" || word == "session" else {
        return try send(parse(word, arguments: args), id: UUID().uuidString) ? 0 : 1
    }
    guard args.isEmpty else { throw Problem("Supply the JSON via stdin.") }
    compact = true
    var count = 0, status: Int32 = 0
    func line(_ data: Data) throws {
        guard count < 128 else { throw Problem("Start a new session after 128 commands.") }
        count += 1
        var id = UUID().uuidString
        do {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Problem("Expected a JSON object.") }
            if let key = object["id"] {
                guard let value = key as? String, value.utf8.count <= 128 else { throw Problem("id must be a short string.") }
                id = value
            }
            if try !send(object, id: id) { status = max(status, 1) }
        } catch let error as Problem {
            printJSON(error.reply(id))
            if error.status == 3 { exit(3) }
            status = max(status, error.status)
        }
    }
    var data = Data()
    while true {
        var chunk = [UInt8](repeating: 0, count: 8192)
        let n = read(STDIN_FILENO, &chunk, chunk.count)
        if n < 0 && errno == EINTR { continue }
        guard n >= 0 else { throw Problem("Could not read stdin.") }
        if n == 0 { if !data.isEmpty { try line(data) }; break }
        for byte in chunk.prefix(n) {
            if byte == 10 {
                if !data.isEmpty {
                    try line(data)
                    data.removeAll(keepingCapacity: true)
                    if word == "--json" { return status }
                }
            } else {
                guard data.count < maxBytes else { throw Problem("Request too large.") }
                data.append(byte)
            }
        }
    }
    guard count > 0 else { throw Problem("No JSON received.") }
    return status
}

do { exit(try run()) }
catch let error as Problem {
    printJSON(error.reply(), to: .standardError)
    exit(error.status)
}
catch {
    printJSON(Problem("Could not encode the request.").reply(), to: .standardError)
    exit(2)
}
