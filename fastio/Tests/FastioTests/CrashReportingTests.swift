import XCTest
@testable import Fastio

@MainActor final class CrashReportingTests: XCTestCase {
    let endpoint = URL(string: "https://publisher.invalid/fastio/crash")!
    let stamp = Date(timeIntervalSince1970: 1_800_000_000)
    private func report() throws -> FastioCrashReport {
        let uuid = "12CA78F9-A14C-46EB-A742-0333BFF101AA"
        let data = try JSONSerialization.data(withJSONObject: [
            "callStacks":[["threadAttributed": true, "callStackRootFrames":[
                ["binaryName": "libmpv", "binaryUUID": uuid, "offsetIntoBinaryTextSegment": 100,
                 "subFrames":[["binaryName":"fastio", "binaryUUID":uuid, "offsetIntoBinaryTextSegment":823,
                               "address": 1234, "symbol":"private/credential", "path":"/Users/secret"]]],
                ["binaryName":"fastio", "binaryUUID":"https://secret", "offsetIntoBinaryTextSegment":100]
            ]]],
            "user":"private person", "request":"https://evil.invalid/?token=secret"
        ])
        return FastioCrashReport(version: "1.0.1", build: "33", architecture: "arm64", signal: 11, exception: 1, stack: data, osTag: "macOS 26.3 (build)")
    }

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "state.json")
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            await Task.yield()
        }
        XCTAssertTrue(condition())
    }

    func testDefaultDenyEndpointValidationAndPreConsentExclusion() async throws {
        for raw in [nil, "http://publisher.invalid/crash", "https://a:b@publisher.invalid/", "https://publisher.invalid/?token=secret"] {
            XCTAssertNil(CrashReporting.validatedEndpoint(raw))
        }
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var requests: [URLRequest] = []
        let app = CrashReporting(endpoint: endpoint, file: file, now: { self.stamp }, send: { requests.append($0); return .init(status: 200) })
        app.start()
        XCTAssertFalse(app.enabled)
        let crash = try report()
        app.receive(crash, begin: stamp, end: stamp, index: 0)
        app.setEnabled(true)
        app.receive(crash, begin: stamp.addingTimeInterval(-1), end: stamp, index: 0)
        app.receive(crash, begin: stamp, end: stamp, index: 0)
        app.setEnabled(false)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(requests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testSanitizedReportAndRetryUseSameIDWithoutDataOrCredentials() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var requests: [URLRequest] = [], waits: [Double] = []
        var clock = stamp
        let app = CrashReporting(endpoint: endpoint, file: file, now: { clock },
            sleep: { interval in waits.append(interval); clock = clock.addingTimeInterval(interval); await Task.yield() },
            send: { request in
                requests.append(request)
                return requests.count == 1 ? .init(status: 429, retryAfter: 120) : .init(status: 201)
            })
        let crash = try report()
        app.setEnabled(true)
        app.receive(crash, begin: stamp, end: stamp, index: 0)
        await waitUntil { requests.count == 2 }
        XCTAssertEqual(waits, [120])
        XCTAssertEqual(requests.first?.url, endpoint)
        XCTAssertEqual(requests.first?.httpMethod, "POST")
        XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(requests.first?.httpBody, requests.last?.httpBody)
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Idempotency-Key"), crash.reportID.uuidString)
        let raw = try XCTUnwrap(requests.first?.httpBody)
        let text = String(decoding: raw, as: UTF8.self)
        for prohibited in ["credential", "private", "secret", "https:", "address", "libmpv", "Users"] {
            XCTAssertFalse(text.contains(prohibited))
        }
        let event = try JSONDecoder().decode(FastioCrashReport.self, from: raw)
        XCTAssertEqual(event.frames.map(\.offset), [823])
        XCTAssertEqual(event.osVersion, "26.3")
        app.receive(try report(), begin: stamp, end: stamp, index: 0)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(requests.count, 2)
        app.setEnabled(false)
    }

    func testPermanentFailureDoesNotRetryAndEndpointRotationRequiresConsent() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var count = 0
        let source = CrashReporting(endpoint: endpoint, file: file, now: { self.stamp }, send: { _ in count += 1; return .init(status: 400) })
        source.setEnabled(true)
        source.receive(try report(), begin: stamp, end: stamp, index: 0)
        await waitUntil { count == 1 }
        let other = CrashReporting(endpoint: URL(string: "https://other.invalid/"), file: file, send: { _ in
            XCTFail("endpoint change reused old consent"); return .init(status: 200)
        })
        other.start()
        XCTAssertFalse(other.enabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testRevokingDuringAnUploadCancelsItAndDeletesRetryState() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var started = false, cancelled = false
        let app = CrashReporting(endpoint: endpoint, file: file, now: { self.stamp }, send: { _ in
            started = true
            do { try await Task.sleep(for: .seconds(30)) }
            catch { cancelled = true; throw error }
            return .init(status: 200)
        })
        app.setEnabled(true)
        app.receive(try report(), begin: stamp, end: stamp, index: 0)
        await waitUntil { started }
        app.setEnabled(false)
        await waitUntil { cancelled }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(app.enabled)
    }

    func testPreviouslyConsentedQueueRetriesAfterRelaunch() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var backedOff = false
        let first = CrashReporting(endpoint: endpoint, file: file, now: { self.stamp },
            sleep: { _ in backedOff = true; try await Task.sleep(for: .seconds(60)) },
            send: { _ in .init(status: 503) })
        let crash = try report()
        first.setEnabled(true)
        first.receive(crash, begin: stamp, end: stamp, index: 0)
        await waitUntil { backedOff }
        var retriedID: String?
        let relaunched = CrashReporting(endpoint: endpoint, file: file,
            now: { self.stamp.addingTimeInterval(61) }, send: { request in
                retriedID = request.value(forHTTPHeaderField: "Idempotency-Key"); return .init(status: 200)
            })
        relaunched.start()
        XCTAssertTrue(relaunched.enabled)
        await waitUntil { retriedID == crash.reportID.uuidString }
        first.setEnabled(false); relaunched.setEnabled(false)
    }

    func testBuildTagsIgnoreUntrustedTextAndOnlyCrashedAppOffsetsAreSent() throws {
        let report = FastioCrashReport(version: "name@example.com", build: "/home/path",
            architecture: "user-mac.local", signal: 2000, exception: -2,
            stack: Data(#"{"callStacks":[{"threadAttributed":false,"callStackRootFrames":[]}]}"#.utf8))
        XCTAssertNil(report.appVersion); XCTAssertNil(report.appBuild); XCTAssertNil(report.architecture)
        XCTAssertNil(report.signal); XCTAssertNil(report.exceptionType); XCTAssertTrue(report.frames.isEmpty)
    }
}
