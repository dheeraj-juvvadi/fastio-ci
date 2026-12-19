import Darwin
import Foundation
import XCTest
@testable import Fastio

@MainActor
final class ParallelFileTransferTests: XCTestCase {
    private let total = 2 << 20
    private var root: URL!
    private var server: Process!
    private var endpoint: URL!
    private var target: URL { root.appendingPathComponent("movie.part") }
    private var slots: URL { root.appendingPathComponent("slots") }
    private var daemon: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("player/target/release/nvp")
    }
    private func requireDaemon() throws {
        guard FileManager.default.isExecutableFile(atPath: daemon.path) else {
            throw XCTSkip("Build the release nvp for this loopback test")
        }
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fio-transfer-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/tests/download_origin.py")
        server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        let project = script.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        server.arguments = [script.path, project.appendingPathComponent("player/target/release/nvp").path, slots.path]
        server.environment = ["PATH":"/usr/bin:/bin", "HOME":root.path, "TMPDIR":root.path]
        for name in ["FASTIO_REQUEST_TRACE", "FASTIO_RUN_ROOT", "FASTIO_TIMING_MEDIA"] {
            server.environment?[name] = ProcessInfo.processInfo.environment[name]
        }
        let output = Pipe()
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        try server.run()
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let port = try XCTUnwrap(Int(line))
        endpoint = URL(string: "http://127.0.0.1:\(port)")!
    }
    override func tearDownWithError() throws {
        if server?.isRunning == true { server.terminate(); server.waitUntilExit() }
        try? FileManager.default.removeItem(at: root)
    }
    private func fetch(_ path: String) async throws -> Int64? {
        try await ParallelFileTransfer.run(url: endpoint.appendingPathComponent(path), destination: target,
            expectedSize: Int64(total), headers: [:], configuration: .ephemeral, slots: slots,
            allowParallel: true, minimum: 1) { _,_ in }
    }
    private func metrics() async throws -> [String: Any] {
        let (data, _) = try await URLSession.shared.data(from: endpoint.appendingPathComponent("stats"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    private func assertBytes(mask: UInt8 = 0) throws {
        let data = try Data(contentsOf: target)
        XCTAssertEqual(data.count, total)
        XCTAssertTrue(data.enumerated().allSatisfy { $0.element == UInt8($0.offset % 251) ^ mask })
    }
    func testParallelDownloadHasFourRangesAndExactFile() async throws {
        let length = try await fetch("valid")
        XCTAssertEqual(length, Int64(total))
        try assertBytes()
        let stats = try await metrics()
        XCTAssertEqual(stats["ranges"] as? Int, 4)
        XCTAssertEqual(stats["peak"] as? Int, 4)
        XCTAssertEqual(stats["full"] as? Int, 0)
    }
    func testThreeOccupiedPlaybackSlotsLeaveOnlyOneDownloadAtATime() async throws {
        try MediaConnectionSlot.createDirectory(slots)
        let holders = (0..<3).map { index in
            let fd = open(slots.appendingPathComponent("slot-\(index)").path, O_RDWR | O_CREAT, 0o600)
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            return fd
        }
        defer { for fd in holders { Darwin.close(fd) } }
        _ = try await fetch("valid")
        let stats = try await metrics()
        XCTAssertEqual(stats["peak"] as? Int,1)
        try assertBytes()
    }
    func testActualDaemonJoinsBusyDownloadWithoutExceedingFour() async throws {
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("player/target/release/nvp")
        guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw XCTSkip("Build the release nvp for this loopback test") }
        let (_, response) = try await URLSession.shared.data(from: endpoint.appendingPathComponent("arm-player"))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200)
        _ = try await fetch("valid")
        var stats = try await metrics()
        let end = Date().addingTimeInterval(10)
        while stats["playerRead"] as? Bool != true && Date() < end {
            try await Task.sleep(for:.milliseconds(50))
            stats = try await metrics()
        }
        XCTAssertEqual(stats["playerError"] as? String,"")
        XCTAssertEqual(stats["playerRead"] as? Bool,true)
        XCTAssertEqual(stats["overlap"] as? Bool,true,"nvp and download must have overlapping origin requests")
        if let sockets = stats["peak"] as? Int, let handlers = stats["peakHandlers"] as? Int {
            print("Loopback transfer peak: \(sockets) live response sockets, \(handlers) response handlers")
        }
        XCTAssertEqual(stats["peak"] as? Int,4)
        try assertBytes()
    }

    func testDownloadProbeWaitsForASharedSlot() async throws {
        try MediaConnectionSlot.createDirectory(slots)
        var holders: [Int32] = []
        defer { for fd in holders { Darwin.close(fd) } }
        for index in 0..<4 {
            let fd = open(slots.appendingPathComponent("slot-\(index)").path, O_RDWR | O_CREAT, 0o600)
            XCTAssertGreaterThanOrEqual(fd, 0)
            holders.append(fd)
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        }

        async let transfer = fetch("valid")
        try await Task.sleep(for: .milliseconds(200))
        let blocked = try await metrics()
        XCTAssertEqual(blocked["heads"] as? Int, 0)
        XCTAssertEqual(blocked["requestPeak"] as? Int, 0)

        Darwin.close(holders.removeLast())
        let length = try await transfer
        XCTAssertEqual(length, Int64(total))
        let completed = try await metrics()
        XCTAssertEqual(completed["heads"] as? Int, 1)
        XCTAssertEqual(completed["requestPeak"] as? Int, 1)
        try assertBytes()
    }

    private func joinWithDaemon(_ mode: String, expectedOpeners: [String]) async throws {
        try requireDaemon()
        let (_, response) = try await URLSession.shared.data(from: endpoint.appendingPathComponent(mode))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        _ = try await fetch("valid")
        let deadline = ContinuousClock.now + .seconds(10)
        var stats = try await metrics()
        while stats["playerRead"] as? Bool != true && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            stats = try await metrics()
        }
        XCTAssertEqual(stats["playerError"] as? String, "")
        XCTAssertEqual(stats["playerRead"] as? Bool, true)
        XCTAssertEqual(stats["peak"] as? Int, 4)
        XCTAssertEqual(stats["requestPeak"] as? Int, 4, "The cap includes HEAD as well as range bodies")
        let openers = try XCTUnwrap(stats["openers"] as? [String: Int])
        for opener in expectedOpeners { XCTAssertGreaterThan(openers[opener, default: 0], 0, opener) }
        try assertBytes()
    }

    func testOriginProbeObeysDownloadBudget() async throws {
        try await joinWithDaemon("arm-probe", expectedOpeners: ["download-probe", "download-segment", "playback-probe"])
    }

    func testRemintedPlaybackStillObeysDownloadBudget() async throws {
        try await joinWithDaemon("arm-remint", expectedOpeners: ["playback-expired", "playback-reminted"])
    }

    func testPrefetchObeysDownloadBudget() async throws {
        try await joinWithDaemon("arm-prefetch", expectedOpeners: ["prefetch"])
    }

    func testExpiredDownloadRemintsAndReusesTransferBudget() async throws {
        let library = root.appendingPathComponent("library")
        var mints: [Bool] = []
        let expired = endpoint.appendingPathComponent("download-expired")
        let refreshed = endpoint.appendingPathComponent("valid")
        let manager = DownloadManager(configuration: .ephemeral, allowParallel: true, minimumSegmentedBytes: 1,
            mintOverride: { _, useCache in
                mints.append(useCache)
                return useCache ? expired : refreshed
            }, rootURL: library, file: root.appendingPathComponent("downloads.json"))
        let file = DebridFile(id: 1, name: "Movie.mkv", sizeBytes: Int64(total))
        let pack = DebridTorrent(id: "fixture", name: "Movie", hash: "fffixture", status: .completed, files: [file])
        XCTAssertEqual(manager.enqueueCloudFiles(pack, selectedIDs: [file.id], account: "fixture"), 1)
        let deadline = ContinuousClock.now + .seconds(10)
        while manager.items.contains(where: { $0.state == .downloading || $0.state == .queued }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(mints, [true, false])
        let item = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(item.state, .completed, item.error ?? "")
        let data = try Data(contentsOf: library.appendingPathComponent(item.fileName))
        XCTAssertEqual(data.count, total)
        XCTAssertTrue(data.enumerated().allSatisfy { $0.element == UInt8($0.offset % 251) })
        let stats = try await metrics()
        XCTAssertEqual(stats["peak"] as? Int, 4)
        let openers = try XCTUnwrap(stats["openers"] as? [String: Int])
        XCTAssertGreaterThan(openers["download-expired", default: 0], 0)
        XCTAssertEqual(openers["download-probe"], 2)
    }

    func testConnectionTimings() async throws {
        guard let media = ProcessInfo.processInfo.environment["FASTIO_TIMING_MEDIA"] else {
            throw XCTSkip("Set FASTIO_TIMING_MEDIA to run the headless timings")
        }
        try requireDaemon()
        let runs = max(1, Int(ProcessInfo.processInfo.environment["FASTIO_TIMING_RUNS"] ?? "") ?? 3)
        let size = try Data(contentsOf: URL(fileURLWithPath: media), options: .mappedIfSafe).count
        for mode in ["download", "startup", "seek-alone", "seek"] {
            for run in 1...runs {
                try tearDownWithError()
                try setUpWithError()
                if mode != "download" {
                    let route = mode == "seek" ? "arm-seek" : mode
                    let (_, response) = try await URLSession.shared.data(from: endpoint.appendingPathComponent(route))
                    XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
                }
                if mode == "download" || mode == "seek" {
                    let path = mode == "seek" ? "timing-seek-download" : "timing-download"
                    let expectedSize = Int64(mode == "seek" ? 12 * size : size)
                    let started = ContinuousClock.now
                    let length = try await ParallelFileTransfer.run(url: endpoint.appendingPathComponent(path),
                        destination: target, expectedSize: expectedSize, headers: [:], configuration: .ephemeral,
                        slots: slots, allowParallel: true, minimum: 1) { _,_ in }
                    XCTAssertEqual(length, expectedSize)
                    if mode == "download" {
                        let elapsed = started.duration(to: .now).components
                        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                        print("CONN4 TIMING download run=\(run) MiBps=\(Double(size) / 1048576 / seconds)")
                        let stats = try await metrics()
                        XCTAssertLessThanOrEqual(try XCTUnwrap(stats["requestPeak"] as? Int), 4)
                        continue
                    }
                }
                let (data, response) = try await URLSession.shared.data(from: endpoint.appendingPathComponent("benchmark-wait"))
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
                let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Double])
                let stats = try await metrics()
                XCTAssertLessThanOrEqual(try XCTUnwrap(stats["requestPeak"] as? Int), 4)
                let milliseconds = try XCTUnwrap(result[mode], "Missing \(mode) sample, \(stats["playerError"] ?? "")")
                print("CONN4 TIMING \(mode) run=\(run) ms=\(milliseconds)")
            }
        }
    }

    func testSeekYieldsOneSegmentAndResumesAtCommittedOffset() async throws {
        async let download = fetch("valid")
        let deadline = ContinuousClock.now + .seconds(5)
        let folder = ParallelFileTransfer.folder(target)
        let waiterURL = slots.appendingPathComponent("playback-waiting")
        while ContinuousClock.now < deadline {
            let stats = try await metrics()
            if stats["active"] as? Int == 4, (stats["starts"] as? [Int])?.count == 4,
               (0..<4).allSatisfy({ segmentSize(folder, $0) > 0 }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let active = try await metrics()
        XCTAssertEqual(active["active"] as? Int, 4)
        let marker = open(waiterURL.path, O_RDWR | O_CLOEXEC)
        guard marker >= 0 else { return XCTFail("Missing playback waiter") }
        defer { Darwin.close(marker) }
        XCTAssertEqual(flock(marker, LOCK_EX | LOCK_NB), 0)
        defer { flock(marker, LOCK_UN) }

        let number = 3
        let signal = open(slots.appendingPathComponent("preempt-\(number)").path, O_RDWR | O_CLOEXEC)
        guard signal >= 0 else { return XCTFail("Missing range watcher") }
        defer { Darwin.close(signal) }
        XCTAssertNotEqual(flock(signal, LOCK_EX | LOCK_NB), 0)
        var byte: UInt8 = 1
        XCTAssertEqual(pwrite(signal, &byte, 1, 0), 1)

        let slot = open(slots.appendingPathComponent("slot-\(number)").path, O_RDWR | O_CLOEXEC)
        guard slot >= 0 else { return XCTFail("Missing range slot") }
        defer { Darwin.close(slot) }
        let closeDeadline = ContinuousClock.now + .seconds(2)
        while flock(slot, LOCK_EX | LOCK_NB) != 0 {
            guard ContinuousClock.now < closeDeadline else { return XCTFail("Yielded slot stayed locked") }
            try await Task.sleep(for: .milliseconds(2))
        }
        // Each range has a distinct lower bound. Find the partial range
        // after the close callback while the seek still holds the slot.
        let width = total / 4
        let downloadDeadline = ContinuousClock.now + .seconds(3)
        var remaining: [(offset: Int, element: Int)]
        repeat {
            remaining = (0..<4).map { ($0, segmentSize(folder, $0)) }.filter { $0.1 < width }
            if remaining.count <= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < downloadDeadline
        XCTAssertEqual(remaining.count, 1)
        guard let yielded = remaining.first else {
            return XCTFail("Missing yielded segment")
        }
        XCTAssertGreaterThan(yielded.element, 0)
        XCTAssertLessThan(yielded.element, width)
        XCTAssertEqual(flock(slot, LOCK_UN), 0)
        XCTAssertEqual(flock(marker, LOCK_UN), 0)

        let length = try await download
        XCTAssertEqual(length, Int64(total))
        try assertBytes()
        let completed = try await metrics()
        let starts = try XCTUnwrap(completed["starts"] as? [Int])
        XCTAssertEqual(starts.sorted(), ([0, width, 2 * width, 3 * width] + [yielded.offset * width + yielded.element]).sorted())
        XCTAssertEqual(completed["requestPeak"] as? Int, 4)
    }

    private func segmentSize(_ folder: URL, _ index: Int) -> Int {
        (try? folder.appendingPathComponent(String(index)).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    func testSeasonPackBurstQueuesEachFileOnceAndChecksEveryEpisode() async throws {
        let library = root.appendingPathComponent("library")
        var streamURLs: [UUID: URL] = [:]
        var mints = 0
        let manager = DownloadManager(configuration: .ephemeral, allowParallel: true, minimumSegmentedBytes: 1,
            mintOverride: { id, _ in mints += 1; return try XCTUnwrap(streamURLs[id]) },
            rootURL: library, file: root.appendingPathComponent("downloads.json"))
        let files = (1...12).map { DebridFile(id: $0, name: "Series.S01E\($0).mkv", sizeBytes: 65536) }
        let pack = DebridTorrent(id: "fixture", name: "Season 1", hash: "fffixture", status: .completed, files: files)
        let selected = Set(files.map(\.id))
        XCTAssertEqual(manager.enqueueCloudFiles(pack, selectedIDs:selected, account:"fixture"),12)
        XCTAssertEqual(manager.enqueueCloudFiles(pack, selectedIDs:selected, account:"fixture"),0)
        XCTAssertEqual(mints,0,"Enqueuing a pack should never mint every link immediately")
        for item in manager.items { streamURLs[item.id] = endpoint.appendingPathComponent("episode/\(try XCTUnwrap(item.fileID))") }
        let deadline = Date().addingTimeInterval(25)
        while manager.items.contains(where: { $0.state == .downloading || $0.state == .queued }) && Date() < deadline {
            try await Task.sleep(for:.milliseconds(25))
        }
        XCTAssertEqual(mints,12)
        for item in manager.items {
            XCTAssertEqual(item.state,.completed,item.error ?? "")
            XCTAssertEqual(try Data(contentsOf:library.appendingPathComponent(item.fileName)),
                           Data(repeating:UInt8(try XCTUnwrap(item.fileID)),count:65536))
        }
        let stats = try await metrics()
        XCTAssertLessThanOrEqual(stats["peak"] as? Int ?? 999,4)
        XCTAssertEqual(stats["ranges"] as? Int,48)
    }

    func testWrongValidatorOrIgnoredRangeFallsBackOnce() async throws {
        for (mode, mask): (String, UInt8) in [("ignore",0),("changed",63)] {
            _ = try await fetch(mode)
            try assertBytes(mask: mask)
            try FileManager.default.removeItem(at: target)
        }
        let stats = try await metrics()
        XCTAssertEqual(stats["full"] as? Int,2)
    }
    func testCancelAndResumeUsesSavedOffsets() async throws {
        let task = Task { try await fetch("valid") }
        let until = Date().addingTimeInterval(3)
        while ParallelFileTransfer.retainedBytes(target) < 8192, Date() < until { try await Task.sleep(for:.milliseconds(10)) }
        task.cancel()
        do { _ = try await task.value; XCTFail("A cancelled file was published") } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertGreaterThan(ParallelFileTransfer.retainedBytes(target),0)
        _ = try await fetch("valid")
        let stats = try await metrics()
        XCTAssertLessThanOrEqual(try XCTUnwrap(stats["requestPeak"] as? Int), 4)
        let starts = try XCTUnwrap(stats["starts"] as? [Int])
        XCTAssertTrue(starts.contains { $0 % (total/4) != 0 })
        try assertBytes()
    }
    func testImmediateQueuePauseAndResumeRetainsInterruptedSlots() async throws {
        let library = root.appendingPathComponent("library")
        let source = endpoint.appendingPathComponent("valid")
        let manager = DownloadManager(configuration: .ephemeral, allowParallel: true, minimumSegmentedBytes: 1,
            mintOverride: { _, _ in source }, rootURL: library, file: root.appendingPathComponent("downloads.json"))
        let file = DebridFile(id: 1, name: "Movie.mkv", sizeBytes: Int64(total))
        let pack = DebridTorrent(id: "fixture", name: "Movie", hash: "fffixture", status: .completed, files: [file])
        XCTAssertEqual(manager.enqueueCloudFiles(pack, selectedIDs: [file.id], account: "fixture"), 1)
        let item = try XCTUnwrap(manager.items.first)
        let final = library.appendingPathComponent(item.fileName)
        let part = final.appendingPathExtension("part")

        let started = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < started {
            let stats = try await metrics()
            if stats["active"] as? Int == 4, ParallelFileTransfer.retainedBytes(part) >= 8192 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let active = try await metrics()
        XCTAssertEqual(active["active"] as? Int, 4)
        XCTAssertGreaterThanOrEqual(ParallelFileTransfer.retainedBytes(part), 8192)
        manager.pause(item.id)
        manager.resume(item.id)

        let finished = ContinuousClock.now + .seconds(10)
        while manager.items.contains(where: { $0.state == .downloading || $0.state == .queued }),
              ContinuousClock.now < finished {
            try await Task.sleep(for: .milliseconds(25))
        }
        let resumed = try XCTUnwrap(manager.items.first)
        XCTAssertEqual(resumed.state, .completed, resumed.error ?? "")
        let stats = try await metrics()
        XCTAssertEqual(stats["requestPeak"] as? Int, 4)
        XCTAssertEqual(stats["heads"] as? Int, 2)
        let starts = try XCTUnwrap(stats["starts"] as? [Int])
        XCTAssertTrue(starts.contains { $0 % (total / 4) != 0 })
        let data = try Data(contentsOf: final)
        XCTAssertEqual(data.count, total)
        XCTAssertTrue(data.enumerated().allSatisfy { $0.element == UInt8($0.offset % 251) })
    }

    func test429PreventsAnotherRangeRequestBeforeCooldown() async throws {
        do { _ = try await fetch("throttle"); XCTFail("Accepted throttled response") }
        catch let error as DownloadError { XCTAssertEqual(error.status,429); XCTAssertGreaterThan(error.retryAfter ?? 0, 40) }
        let before = try await metrics()["ranges"] as? Int
        do { _ = try await fetch("valid"); XCTFail("Started during shared cooldown") }
        catch let error as DownloadError { XCTAssertEqual(error.status,429) }
        let after = try await metrics()["ranges"] as? Int
        XCTAssertEqual(after,before)
    }
}

final class DownloadCloseDeadlineTests: XCTestCase {
    func testCompletionReleasesTheSlotAndSuppressesFallback() async {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let close = DownloadCloseDeadline(queue: queue, cap: .milliseconds(100))
        let released = expectation(description: "close callback released the slot")
        let fallback = expectation(description: "watchdog did not release a confirmed close")
        fallback.isInverted = true
        queue.addOperation {
            close.wait { timedOut in
                if timedOut { fallback.fulfill() } else { released.fulfill() }
            }
            close.confirm()
        }
        await fulfillment(of: [released, fallback], timeout: 0.3)
    }

    func testMissingCloseSignalReleasesOnceAtTheCap() async {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let close = DownloadCloseDeadline(queue: queue, cap: .milliseconds(25))
        let released = expectation(description: "watchdog released the slot")
        let lateCallback = expectation(description: "late completion was ignored")
        queue.addOperation {
            close.wait { timedOut in
                XCTAssertTrue(timedOut)
                released.fulfill()
                queue.addOperation {
                    close.confirm()
                    lateCallback.fulfill()
                }
            }
        }
        await fulfillment(of: [released, lateCallback], timeout: 2, enforceOrder: true)
    }
}
