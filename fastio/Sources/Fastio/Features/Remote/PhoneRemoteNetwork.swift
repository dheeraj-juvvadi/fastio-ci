import Darwin
import Foundation
import Network

/// Bind one private IPv4 address on a physical link. A second, independent
/// check admits only other hosts in that address's directly attached subnet.
struct PhoneRemoteLAN: Equatable {
    let address: IPv4Address
    private let mask: UInt32
    private let local: UInt32

    init?(address: IPv4Address, netmask: IPv4Address) {
        let local = Self.value(address)
        let mask = Self.value(netmask)
        let hostBits = ~mask
        guard Self.isPrivate(local), (3...0x00ff_ffff).contains(hostBits),
              hostBits & (hostBits + 1) == 0, local & hostBits != 0, local & hostBits != hostBits else { return nil }
        self.address = address
        self.mask = mask
        self.local = local
    }

    var host: String { address.rawValue.map { String($0) }.joined(separator: ".") }

    func permits(_ address: IPv4Address) -> Bool {
        let remote = Self.value(address)
        return Self.isPrivate(remote) && remote != local && remote & mask == local & mask
            && remote & ~mask != 0 && remote & ~mask != ~mask
    }

    private static func value(_ address: IPv4Address) -> UInt32 {
        address.rawValue.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func isPrivate(_ value: UInt32) -> Bool {
        value >> 24 == 10 || value >> 20 == 0xac1 || value >> 16 == 0xc0a8
    }

    static func route(on path: NWPath) -> (NWInterface, Self)? {
        guard path.status == .satisfied, path.supportsIPv4 else { return nil }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(first) }
        for interface in path.availableInterfaces where
            (interface.type == .wifi || interface.type == .wiredEthernet) && path.usesInterfaceType(interface.type) {
            var entry: UnsafeMutablePointer<ifaddrs>? = first
            while let current = entry {
                let item = current.pointee
                entry = item.ifa_next
                guard String(cString: item.ifa_name) == interface.name, let local = item.ifa_addr,
                      local.pointee.sa_family == UInt8(AF_INET), let mask = item.ifa_netmask,
                      let address = ipv4(local), let netmask = ipv4(mask),
                      let network = Self(address: address, netmask: netmask) else { continue }
                return (interface, network)
            }
        }
        return nil
    }

    private static func ipv4(_ address: UnsafePointer<sockaddr>) -> IPv4Address? {
        address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { socket in
            withUnsafeBytes(of: socket.pointee.sin_addr.s_addr) { IPv4Address(Data($0)) }
        }
    }
}

/// The HTTP listener has exactly one static resource. It never reads the QR
/// fragment or accepts an action, body, second request or protocol upgrade.
enum PhoneRemoteRequest: Equatable {
    case incomplete, page, reject

    static let maximumBytes = 8192
    static let subprotocolName = "fastio-remote-v1"

    static func read(_ bytes: Data, authority: String) -> Self {
        guard bytes.count <= maximumBytes else { return .reject }
        guard let end = bytes.range(of: Data([13, 10, 13, 10])) else {
            return bytes.count == maximumBytes ? .reject : .incomplete
        }
        guard end.upperBound == bytes.endIndex,
              let text = String(data: bytes[..<end.lowerBound], encoding: .ascii) else { return .reject }
        let lines = text.components(separatedBy: "\r\n")
        guard lines.first == "GET / HTTP/1.1", lines.count <= 64 else { return .reject }
        var hasHost = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line.utf8.allSatisfy({ (32...126).contains($0) || $0 == 9 }) else { return .reject }
            let name = line[..<colon].lowercased()
            guard name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else { return .reject }
            switch name {
            case "host":
                guard !hasHost, line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) == authority else { return .reject }
                hasHost = true
            case "transfer-encoding", "content-length", "upgrade", "expect": return .reject
            default: break
            }
        }
        return hasHost ? .page : .reject
    }

    static func allowsSocket(protocols: [String], headers: [(name: String, value: String)], origin: String) -> Bool {
        let origins = headers.filter { $0.name.lowercased() == "origin" }
        return protocols == [subprotocolName] && origins.count == 1 && origins.first?.value == origin
    }
}
