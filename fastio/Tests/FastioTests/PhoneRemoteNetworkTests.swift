import Foundation
import Network
import Testing
@testable import Fastio

struct PhoneRemoteNetworkTests {
    @Test(arguments: ["10.0.0.10", "172.16.10.4", "172.31.252.10", "192.168.44.12"])
    func privateInterface(_ ip: String) throws {
        let address = try #require(IPv4Address(ip))
        let mask = try #require(IPv4Address("255.255.255.0"))
        let network = try #require(PhoneRemoteLAN(address: address, netmask: mask))
        #expect(network.host == ip)
        #expect(!network.permits(address))
    }

    @Test(arguments: ["0.0.0.0", "127.0.0.1", "169.254.1.1", "172.15.0.7", "172.32.0.7",
                       "100.64.0.7", "192.0.2.10", "192.168.0.0", "192.168.0.255", "239.1.1.1"])
    func rejectsNonPrivateAndReservedInterfaces(_ ip: String) throws {
        let address = try #require(IPv4Address(ip))
        let mask = try #require(IPv4Address("255.255.255.0"))
        #expect(PhoneRemoteLAN(address: address, netmask: mask) == nil)
    }

    @Test func onlyOtherHostsOnTheSameLink() throws {
        func ip(_ text: String) throws -> IPv4Address { try #require(IPv4Address(text)) }
        let address = try ip("192.168.9.5")
        let mask = try ip("255.255.255.128")
        let lan = try #require(PhoneRemoteLAN(address: address, netmask: mask))
        let phone = try ip("192.168.9.33")
        #expect(lan.permits(phone))
        for value in ["192.168.9.0", "192.168.9.127", "192.168.9.128", "192.168.9.130", "10.0.0.2", "203.0.113.4"] {
            let remote = try ip(value)
            #expect(!lan.permits(remote))
        }
        for invalid in ["0.0.0.0", "255.0.255.0", "255.255.255.254", "255.255.255.255"] {
            let invalidMask = try ip(invalid)
            #expect(PhoneRemoteLAN(address: address, netmask: invalidMask) == nil)
        }
    }

    private let authority = "192.168.9.5:50123"

    @Test func staticPageOnlyAtTheExactLocalAddress() {
        func parse(_ request: String) -> PhoneRemoteRequest {
            PhoneRemoteRequest.read(Data(request.utf8), authority: authority)
        }
        let start = "GET / HTTP/1.1\r\nHost: " + authority
        #expect(parse(start) == .incomplete)
        #expect(parse(start + "\r\nAccept: text/html\r\n\r\n") == .page)
        #expect(parse(start + "\r\n\r\nextra") == .reject)
        #expect(parse(start + "\r\nHost: " + authority + "\r\n\r\n") == .reject)
        #expect(parse(start + "\r\nContent-Length: 3\r\n\r\n") == .reject)
        #expect(parse(start + "\r\nTransfer-Encoding: chunked\r\n\r\n") == .reject)
        #expect(parse("GET / HTTP/1.1\r\nHost: other.invalid\r\n\r\n") == .reject)
        #expect(parse(String(repeating: "x", count: PhoneRemoteRequest.maximumBytes)) == .reject)
        for line in ["POST / HTTP/1.1", "GET /?token=value HTTP/1.1", "GET /play HTTP/1.1"] {
            #expect(parse(line + "\r\nHost: " + authority + "\r\n\r\n") == .reject)
        }
    }

    @Test func browserHandshakeRequiresTheExpectedOriginAndProtocol() {
        let origin = "http://" + authority
        let protocols = [PhoneRemoteRequest.subprotocolName]
        let allowed = PhoneRemoteRequest.allowsSocket(protocols: protocols, headers: [("oRiGin", origin)], origin: origin)
        #expect(allowed)
        #expect(!PhoneRemoteRequest.allowsSocket(protocols: [], headers: [("Origin", origin)], origin: origin))
        #expect(!PhoneRemoteRequest.allowsSocket(protocols: protocols, headers: [], origin: origin))
        #expect(!PhoneRemoteRequest.allowsSocket(protocols: protocols, headers: [("Origin", "null")], origin: origin))
        #expect(!PhoneRemoteRequest.allowsSocket(protocols: protocols, headers: [("Origin", origin), ("Origin", origin)], origin: origin))
    }

    @Test func phonePageIsSelfContainedAndUncached() throws {
        let response = PhoneRemotePage.response(host: "192.168.9.5", port: 50124)
        let text = String(decoding: response, as: UTF8.self)
        let pieces = text.components(separatedBy: "\r\n\r\n")
        try #require(pieces.count == 2)
        let headers = pieces[0], html = pieces[1]
        #expect(headers.contains("Content-Length: \(html.utf8.count)\r\n"))
        #expect(headers.contains("Cache-Control: no-store"))
        #expect(headers.contains("Referrer-Policy: no-referrer"))
        #expect(headers.contains("default-src 'none'"))
        #expect(headers.contains("connect-src ws://192.168.9.5:50124"))
        #expect(headers.contains("frame-ancestors 'none'"))
        #expect(html.contains("history.replaceState"))
        #expect(html.contains("ws://192.168.9.5:50124/"))
        for forbidden in ["__NONCE__", "__SOCKET__", "__PROTOCOL__", "https://", "localStorage",
                          "sessionStorage", "document.cookie", "mediaKey", "sessionID", "innerHTML"] {
            #expect(!html.contains(forbidden))
        }
    }

    @Test func randomTicketsFitFragmentsWithoutEscaping() {
        let first = PhoneRemoteRandom.token()
        #expect(first != PhoneRemoteRandom.token())
        #expect(first.utf8.count == 43)
        #expect(first.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
    }
}
