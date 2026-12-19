import Foundation
import Network

/// Two ephemeral ports on one explicit private address. The first can only
/// return the static page. Network.framework handles the WebSocket handshake,
/// framing, message limits and ping replies on the second. Both listeners
/// close as soon as the controller consumes the QR ticket.
@MainActor final class PhoneRemoteServer: PhoneRemoteTransport {
    private let monitor = NWPathMonitor()
    private var report: (@MainActor (PhoneRemoteEvent) -> Void)?
    private var route: (interface: NWInterface, lan: PhoneRemoteLAN)?
    private var page: NWListener?
    private var socket: NWListener?
    private var clients: [UUID: NWConnection] = [:]
    private var selected: UUID?
    private var authority: String?
    private var response: Data?

    func start(_ report: @escaping @MainActor (PhoneRemoteEvent) -> Void) {
        self.report = report
        monitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated { self?.pathChanged(path) }
        }
        monitor.start(queue: .main)
    }

    private func pathChanged(_ path: NWPath) {
        guard report != nil else { return }
        guard let (interface, lan) = PhoneRemoteLAN.route(on: path) else { fail(); return }
        if let route {
            if route.interface != interface || route.lan != lan { fail() }
            return
        }
        route = (interface, lan)
        listen(interface: interface, lan: lan, origin: nil)
    }

    private func listen(interface: NWInterface, lan: PhoneRemoteLAN, origin: String?) {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredInterface = interface
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(lan.address), port: .any)
        parameters.acceptLocalOnly = true
        parameters.includePeerToPeer = false
        parameters.allowLocalEndpointReuse = false
        if let origin {
            let options = NWProtocolWebSocket.Options()
            options.autoReplyPing = true
            options.maximumMessageSize = 128
            options.setClientRequestHandler(.main) { protocols, headers in
                let allow = PhoneRemoteRequest.allowsSocket(protocols: protocols, headers: headers, origin: origin)
                return .init(status: allow ? .accept : .reject,
                             subprotocol: allow ? PhoneRemoteRequest.subprotocolName : nil)
            }
            parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        }
        guard let listener = try? NWListener(using: parameters) else { fail(); return }
        if origin == nil { page = listener } else { socket = listener }
        listener.newConnectionLimit = 32
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.report != nil, self.selected == nil else { return }
                switch state {
                case .ready: self.becameReady(listener)
                case .failed, .cancelled: self.fail()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { connection.cancel(); return }
                self.accept(connection, webSocket: origin != nil)
            }
        }
        listener.start(queue: .main)
    }

    private func becameReady(_ listener: NWListener) {
        guard let route, let port = listener.port, port != .any else { fail(); return }
        if listener === page, socket == nil {
            let address = "\(route.lan.host):\(port.rawValue)"
            authority = address
            listen(interface: route.interface, lan: route.lan, origin: "http://" + address)
        } else if listener === socket, let authority, response == nil {
            response = PhoneRemotePage.response(host: route.lan.host, port: port.rawValue)
            report?(.listening("http://" + authority))
        }
    }

    private func accept(_ connection: NWConnection, webSocket: Bool) {
        guard report != nil, selected == nil, response != nil, clients.count < 6,
              case .hostPort(.ipv4(let address), _) = connection.endpoint,
              route?.lan.permits(address) == true else { connection.cancel(); return }
        let id = UUID()
        clients[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, self.clients[id] != nil else { return }
                switch state {
                case .ready:
                    if webSocket { self.readMessage(id) } else { self.readRequest(id, bytes: Data()) }
                case .failed, .cancelled, .waiting: self.reject(id)
                default: break
                }
            }
        }
        connection.start(queue: .main)
        // Half-open clients and browsers that never send a ticket cannot
        // occupy a slot indefinitely. A claimed socket has its own deadline.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if let self, self.selected != id { self.reject(id) }
        }
    }

    private func readRequest(_ id: UUID, bytes: Data, fragments: Int = 0) {
        let limit = PhoneRemoteRequest.maximumBytes - bytes.count
        guard limit > 0, fragments < 32 else { reject(id); return }
        clients[id]?.receive(minimumIncompleteLength: 1, maximumLength: limit) { [weak self] chunk, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let client = self.clients[id] else { return }
                guard error == nil, let chunk, !chunk.isEmpty, let authority = self.authority,
                      let response = self.response else { self.reject(id); return }
                let message = bytes + chunk
                switch PhoneRemoteRequest.read(message, authority: authority) {
                case .incomplete where !done: self.readRequest(id, bytes: message, fragments: fragments + 1)
                case .page:
                    client.send(content: response, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { [weak self] _ in
                        MainActor.assumeIsolated { self?.reject(id) }
                    })
                default: self.reject(id)
                }
            }
        }
    }

    private func readMessage(_ id: UUID) {
        clients[id]?.receiveMessage { [weak self] data, context, complete, error in
            MainActor.assumeIsolated {
                guard let self, self.clients[id] != nil else { return }
                guard error == nil, complete, let data, data.count <= 128,
                      let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                        as? NWProtocolWebSocket.Metadata, metadata.opcode == .text,
                      let message = String(data: data, encoding: .utf8) else { self.reject(id); return }
                self.report?(.message(id, message))
                if self.clients[id] != nil { self.readMessage(id) }
            }
        }
    }

    func keepOnly(_ peer: UUID) {
        selected = peer
        closeListeners()
        for id in Array(clients.keys) where id != peer { reject(id) }
    }

    func reject(_ peer: UUID) {
        guard let client = clients.removeValue(forKey: peer) else { return }
        client.cancel()
        if selected == peer { report?(.closed(peer)) }
    }

    func send(_ update: PhoneRemoteUpdate, to peer: UUID) {
        guard selected == peer, let connection = clients[peer],
              let data = try? JSONEncoder().encode(update) else { return }
        let context = NWConnection.ContentContext(identifier: "remote",
            metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: data, contentContext: context, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            if error != nil { MainActor.assumeIsolated { self?.reject(peer) } }
        })
    }

    private func fail() { report?(.unavailable) }

    private func closeListeners() {
        page?.cancel()
        socket?.cancel()
        page = nil
        socket = nil
        authority = nil
        response = nil
    }

    func stop() {
        report = nil
        monitor.cancel()
        closeListeners()
        selected = nil
        for client in clients.values { client.cancel() }
        clients.removeAll()
        route = nil
    }

    deinit {
        monitor.cancel()
        page?.cancel()
        socket?.cancel()
        for client in clients.values { client.cancel() }
    }
}
