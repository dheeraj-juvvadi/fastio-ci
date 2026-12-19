import Foundation

/// Supabase Phoenix v1 text frames, on the pinned upstream private topic.
/// A socket opening is not a subscribed channel: only a matching successful
/// phx_reply enables broadcasts. Each reconnect owns a new socket and join ref.
@MainActor
protocol PartyRealtimeConnecting: AnyObject {
    func start(onEvent: @escaping (String, Data) -> Void, onConnection: @escaping (Bool) -> Void)
    func send(event: String, payload: Data) async throws
    func track(_ payload: Data) async throws
    func close()
}

@MainActor
protocol PartyWebSocket: AnyObject {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close()
}

@MainActor
private final class PartyURLSocket: PartyWebSocket {
    let task: URLSessionWebSocketTask
    init(url: URL, session: URLSession) {
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 128 * 1024
        task.resume()
    }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): return text
        case .data: throw PartyFailure(code: "response") // v1 is text-only
        @unknown default: throw PartyFailure(code: "response")
        }
    }
    func close() { task.cancel(with: .goingAway, reason: nil) }
}

@MainActor
final class PartyRealtime: PartyRealtimeConnecting {
    typealias Token = () async throws -> String
    private let topic: String
    private let memberID: String
    private let token: Token
    private let makeSocket: () throws -> any PartyWebSocket
    private var joinTimeout: Duration = .seconds(10)
    private var heartbeatInterval: Duration = .seconds(25)
    private var socket: (any PartyWebSocket)?
    private var receiver: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var generation = 0
    private var joinRef = ""
    private var subscribed = false
    private var pendingHeartbeat: String?
    private var onEvent: ((String, Data) -> Void)?
    private var onConnection: ((Bool) -> Void)?

    init(baseURL: URL, publishableKey: String, partyID: String, memberID: String,
         session: URLSession = .shared, token: @escaping Token) {
        topic = "realtime:watch-party:" + partyID
        self.memberID = memberID
        self.token = token
        makeSocket = {
            guard var components = URLComponents(url: baseURL.appendingPathComponent("realtime/v1/websocket"), resolvingAgainstBaseURL: false),
                  ["https", "http"].contains(components.scheme) else { throw PartyFailure(code: "unavailable") }
            components.scheme = components.scheme == "https" ? "wss" : "ws"
            components.queryItems = [URLQueryItem(name: "apikey", value: publishableKey), URLQueryItem(name: "vsn", value: "1.0.0")]
            guard let url = components.url else { throw PartyFailure(code: "unavailable") }
            return PartyURLSocket(url: url, session: session)
        }
    }
    // Same wire implementation, controlled socket for offline contract tests.
    init(partyID: String, memberID: String, token: @escaping Token,
         joinTimeout: Duration = .seconds(10), heartbeatInterval: Duration = .seconds(25),
         makeSocket: @escaping () throws -> any PartyWebSocket) {
        topic = "realtime:watch-party:" + partyID
        self.memberID = memberID; self.token = token; self.makeSocket = makeSocket
        self.joinTimeout = joinTimeout; self.heartbeatInterval = heartbeatInterval
    }

    func start(onEvent: @escaping (String, Data) -> Void, onConnection: @escaping (Bool) -> Void) {
        close()
        self.onEvent = onEvent; self.onConnection = onConnection
        let epoch = generation
        joinRef = UUID().uuidString
        receiver = Task { [weak self] in
            guard let self else { return }
            do {
                let access = try await token()
                guard epoch == generation, !Task.isCancelled else { return }
                let wire = try makeSocket()
                socket = wire
                try await push(event: "phx_join", payload: [
                    "config": ["private": true, "broadcast": ["self": false, "ack": false],
                               "presence": ["key": memberID, "enabled": true]], "access_token": access
                ], ref: joinRef)
                guard epoch == generation else { return }
                startTimer(epoch: epoch)
                while !Task.isCancelled, epoch == generation {
                    let text = try await wire.receive()
                    guard epoch == generation else { return }
                    try receive(text)
                }
            } catch { if epoch == generation { disconnect() } }
        }
    }

    func send(event: String, payload: Data) async throws {
        guard subscribed else { throw PartyFailure(code: "network") }
        let epoch = generation
        do {
            let object = try JSONSerialization.jsonObject(with: payload)
            try await push(event: "broadcast", payload: ["type": "broadcast", "event": event, "payload": object])
        } catch {
            if epoch == generation { disconnect() }
            throw error
        }
    }

    func track(_ payload: Data) async throws {
        guard subscribed else { throw PartyFailure(code: "network") }
        let value = try JSONSerialization.jsonObject(with: payload)
        try await push(event: "presence", payload: ["type": "presence", "event": "track", "payload": value])
    }

    private func receive(_ text: String) throws {
        guard text.utf8.count <= 128 * 1024,
              let frame = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let frameTopic = frame["topic"] as? String,
              let event = frame["event"] as? String,
              let payload = frame["payload"] as? [String: Any] else { return }
        let ref = frame["ref"] as? String
        if frameTopic == "phoenix", event == "phx_reply", ref == pendingHeartbeat,
           payload["status"] as? String == "ok" { pendingHeartbeat = nil; return }
        guard frameTopic == topic else { return }
        if let join = frame["join_ref"] as? String, join != joinRef { return }
        if event == "phx_reply", ref == joinRef {
            guard payload["status"] as? String == "ok" else { throw PartyFailure(code: "unavailable") }
            guard !subscribed else { return }
            subscribed = true; onConnection?(true)
        } else if event == "phx_error" || event == "phx_close" {
            throw PartyFailure(code: "network")
        } else if event == "system", payload["status"] as? String == "error" {
            throw PartyFailure(code: "unavailable")
        } else if subscribed, event == "presence_state" || event == "presence_diff" {
            onEvent?("_" + event, try JSONSerialization.data(withJSONObject: payload))
        } else if subscribed, event == "broadcast", let name = payload["event"] as? String, !name.hasPrefix("_"),
                  let value = payload["payload"] as? [String: Any] {
            onEvent?(name, try JSONSerialization.data(withJSONObject: value))
        }
    }

    private func push(event: String, payload: [String: Any], ref: String = UUID().uuidString, heartbeat: Bool = false) async throws {
        guard let socket else { throw PartyFailure(code: "network") }
        let frame: [String: Any] = ["topic": heartbeat ? "phoenix" : topic, "event": event,
                                   "payload": payload, "ref": ref, "join_ref": heartbeat ? NSNull() : joinRef]
        let data = try JSONSerialization.data(withJSONObject: frame)
        try await socket.send(String(decoding: data, as: UTF8.self))
    }

    private func startTimer(epoch: Int) {
        timer = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: joinTimeout)
                guard epoch == generation, subscribed else { throw PartyFailure(code: "network") }
                while !Task.isCancelled, epoch == generation {
                    guard pendingHeartbeat == nil else { throw PartyFailure(code: "network") }
                    // AuthStore refreshes expiring tokens; the closure checks account/server scope.
                    let access = try await token()
                    guard epoch == generation, !Task.isCancelled else { return }
                    try await push(event: "access_token", payload: ["access_token": access])
                    let ref = UUID().uuidString
                    pendingHeartbeat = ref
                    try await push(event: "heartbeat", payload: [:], ref: ref, heartbeat: true)
                    try await Task.sleep(for: heartbeatInterval)
                }
            } catch { if epoch == generation { disconnect() } }
        }
    }
    private func disconnect() {
        let callback = onConnection
        close()
        callback?(false)
    }
    func close() {
        generation += 1
        receiver?.cancel(); receiver = nil
        timer?.cancel(); timer = nil
        socket?.close(); socket = nil
        subscribed = false; pendingHeartbeat = nil
        onEvent = nil; onConnection = nil
    }
}
