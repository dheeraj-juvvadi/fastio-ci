import Foundation
import XCTest
@testable import Fastio

@MainActor
final class ScenePreviewFrameAccuracyTests: XCTestCase {
    func testOffscreenFrameAccuracyAndCancellation() async throws {
        guard let path = ProcessInfo.processInfo.environment["FASTIO_FRAME_ACCURACY_WORKSPACE"] else {
            throw XCTSkip("Opt in with FASTIO_FRAME_ACCURACY_WORKSPACE and the Fastio build wrapper")
        }
        let workspace = URL(fileURLWithPath: path, isDirectory: true)
        let review = workspace.appendingPathComponent(".review", isDirectory: true)
        let run = review.appendingPathComponent("f", isDirectory: true)
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        let logURL = review.appendingPathComponent("frame-accuracy.log")
        try Data().write(to: logURL)
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }

        let harness = Process()
        harness.executableURL = workspace.deletingLastPathComponent().appendingPathComponent("bin/bg")
        harness.arguments = ["/opt/homebrew/bin/python3.12", "-B", ".review/frame-accuracy.py"]
        harness.currentDirectoryURL = workspace
        harness.environment = ProcessInfo.processInfo.environment.merging(["BG_QOS": "utility"]) { _, new in new }
        harness.standardOutput = log
        harness.standardError = log
        let activity = ProcessInfo.processInfo.beginActivity(options: [.latencyCritical, .userInitiatedAllowingIdleSystemSleep],
                                                               reason: "Headless scene frame accuracy")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        try harness.run()
        defer { if harness.isRunning { harness.terminate() } }

        let activeDirectory = run.appendingPathComponent("active")
        var directory: URL?
        var previous: String?
        var worker = ScenePreview()
        var active: Task<Void, Never>?
        while harness.isRunning {
            let currentDirectory = (try? String(contentsOf: activeDirectory, encoding: .utf8))
                .map { URL(fileURLWithPath: $0, isDirectory: true) }
            let payload = currentDirectory.flatMap {
                try? String(contentsOf: $0.appendingPathComponent("request.tsv"), encoding: .utf8)
            }
            if currentDirectory != directory {
                active?.cancel()
                await worker.close()
                worker = ScenePreview()
                directory = currentDirectory
                previous = nil
            }
            if payload != previous {
                active?.cancel()
                previous = payload
                if let fields = payload?.split(separator: "\t"), fields.count == 3,
                   let request = ScenePreviewRequest(String(fields[2])), let directory {
                    let step = String(fields[0])
                    let tier = String(fields[1])
                    let proxyText = try String(contentsOf: directory.appendingPathComponent("proxy.txt"), encoding: .utf8)
                    let proxy = try XCTUnwrap(URL(string: proxyText.trimmingCharacters(in: .whitespacesAndNewlines)))
                    let sheet: ScenePreviewSheet? = tier == "sheet"
                        ? .vtt(URLRequest(url: directory.appendingPathComponent("sprite.vtt"))) : nil
                    let token = (try? String(contentsOf: directory.appendingPathComponent("preview-token"), encoding: .utf8))
                        .flatMap(UUID.init(uuidString:))
                    active = Task(priority: .utility) { [worker] in
                        let image = await worker.frame(request, input: .proxy(proxy), sheet: sheet,
                                                       network: tier == "network" || tier == "slow", token: token)
                        guard !Task.isCancelled else { return }
                        let result = image.map { "\($0.source)\t\($0.url.path)" } ?? "missing"
                        do {
                            try result.write(to: directory.appendingPathComponent("reply-\(request.id)"),
                                             atomically: true, encoding: .utf8)
                        } catch {
                            XCTFail("\(step) reply could not be written: \(error)")
                        }
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(8))
        }
        active?.cancel()
        await active?.value
        await worker.close()
        let details = try String(contentsOf: logURL, encoding: .utf8).suffix(6_000)
        XCTAssertEqual(harness.terminationStatus, 0, String(details))
    }
}
