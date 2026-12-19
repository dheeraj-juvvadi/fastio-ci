import Foundation
import Darwin

// fastioctl: talk to a running Fastio. Prints one JSON reply; exit 0 on ok,
// 1 when Fastio refused, 2 for usage, 3 when Fastio is not reachable.

let usage = """
usage: fastioctl [--socket PATH] COMMAND [key=value ...]
       fastioctl commands                 every command and its arguments
       fastioctl state
       fastioctl search query="dune" limit=5
       fastioctl open id=movie/tt15239678
       fastioctl stats period=2026-12
       fastioctl player.seek by=-10

Values are read as JSON when they parse (numbers, true, false), otherwise as text.
Turn access on in Fastio: Settings, Advanced, Control from other apps.
"""

func fail(_ code: Int32, _ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

var arguments = Array(CommandLine.arguments.dropFirst())
var path = ProcessInfo.processInfo.environment["FASTIO_CONTROL_SOCKET"]
    ?? NSHomeDirectory() + "/Library/Application Support/fastio/control/v1.sock"
if arguments.first == "--socket" {
    guard arguments.count >= 2 else { fail(2, usage) }
    path = arguments[1]
    arguments.removeFirst(2)
}
guard let command = arguments.first, command != "-h", command != "--help" else { fail(2, usage) }
var args: [String: Any] = [:]
for pair in arguments.dropFirst() {
    guard let split = pair.firstIndex(of: "="), split != pair.startIndex else { fail(2, "Expected key=value, got \(pair)\n\n\(usage)") }
    let raw = String(pair[pair.index(after: split)...])
    let value = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed)
    // Text arguments that look numeric ("2026") still arrive as text.
    let name = String(pair[..<split])
    args[name] = ["query", "id", "period", "route", "page"].contains(name) ? raw : (value ?? raw)
}

var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { fail(3, "The socket path is too long.") }
withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
let fd = socket(AF_UNIX, SOCK_STREAM, 0)
let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
}
guard fd >= 0, connected == 0 else {
    fail(3, "Fastio is not answering. Open it and turn on Settings, Advanced, Control from other apps.")
}
var uid = uid_t(0), gid = gid_t(0)
guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { fail(3, "That socket belongs to another user.") }
var limit = timeval(tv_sec: 45, tv_usec: 0)
setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))

let request: [String: Any] = ["v": 1, "id": UUID().uuidString, "cmd": command, "args": args]
guard var data = try? JSONSerialization.data(withJSONObject: request) else { fail(2, "The arguments could not be encoded.") }
data.append(0x0A)
data.withUnsafeBytes { raw in
    var offset = 0
    while offset < raw.count {
        let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
        guard written > 0 else { fail(3, "The connection closed.") }
        offset += written
    }
}
var reply = Data()
var chunk = [UInt8](repeating: 0, count: 16384)
while !reply.contains(0x0A) {
    let count = read(fd, &chunk, chunk.count)
    guard count > 0 else { fail(3, "Fastio closed the connection without answering.") }
    reply.append(contentsOf: chunk[0..<count])
}
close(fd)
guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
      let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
    fail(3, "The reply was not JSON.")
}
print(String(decoding: pretty, as: UTF8.self))
exit(object["ok"] as? Bool == true ? 0 : 1)
