import Combine
import Darwin
import FastioRecs
import FastioRecsBridge
import Foundation
import Testing
import XCTest

@testable import Fastio

final class ForYouRecsTests: XCTestCase {
    func testResolvedTelemetryKeepsOriginalProfileAndAttribution() throws {
        let media = try XCTUnwrap(RecsMedia(id: "imdb:tt0944947", type: .series))
        var event = Event(key: "seek-a", profile: "first-profile", title: TitleID(.tv, 0),
                          date: Date(timeIntervalSince1970: 100), source: .app, signal: .seek, value: 1)
        event.session = "browse-a"
        event.playbackSession = "playback-a"
        event.impression = "impression-a"
        event.row = "Top picks"
        event.slot = 2
        event.season = 1
        event.episode = 3
        event.propensity = 0.7
        event.telemetry = PlayerTelemetry(fromSeconds: 100, toSeconds: 120)
        let batch = try JSONEncoder().encode([RecsRecord(media: media, event: event)])
        let record = try XCTUnwrap(JSONDecoder().decode([RecsRecord].self, from: batch).first)
        let resolved = record.resolved(to: 1399)

        XCTAssertEqual(record.media.imdb, "tt0944947")
        XCTAssertEqual(resolved.title, TitleID(.tv, 1399))
        XCTAssertEqual(resolved.profile, "first-profile")
        XCTAssertEqual(resolved.key, event.key)
        XCTAssertEqual(resolved.date, event.date)
        XCTAssertEqual(resolved.session, "browse-a")
        XCTAssertEqual(resolved.playbackSession, "playback-a")
        XCTAssertEqual(resolved.impression, "impression-a")
        XCTAssertEqual(resolved.row, "Top picks")
        XCTAssertEqual(resolved.slot, 2)
        XCTAssertEqual(resolved.season, 1)
        XCTAssertEqual(resolved.episode, 3)
        XCTAssertEqual(resolved.propensity, 0.7)
        XCTAssertEqual(resolved.telemetry?.fromSeconds, 100)
        XCTAssertEqual(resolved.telemetry?.toSeconds, 120)
        XCTAssertNil(resolved.telemetry?.segment)
    }

    func testNightBudgetSpansMidnightAndProfileIndependentRefreshAtThree() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        let before = try Date("2026-12-09T02:59:00+05:30", strategy: .iso8601)
        let after = before.addingTimeInterval(120)
        XCTAssertEqual(RecsWork.nightKey(now: before, calendar: calendar), "2026-12-08")
        XCTAssertEqual(RecsWork.nightKey(now: after, calendar: calendar), "2026-12-09")
        XCTAssertEqual(RecsWork.nightKey(now: before, calendar: calendar, rolloverHour: 12),
                       RecsWork.nightKey(now: after, calendar: calendar, rolloverHour: 12))
    }

    @MainActor
    func testTypingLetterboxdUsernamePublishesOnceOnCommit() throws {
        let settings = Settings.shared
        let profile = try XCTUnwrap(settings.activeProfileID)
        let key = profile.uuidString
        let original = settings.perProfile[key]
        if original != nil { settings.perProfile[key] = nil }
        defer { settings.perProfile[key] = original }

        var publishes = 0
        let observation = settings.objectWillChange.sink { _ in publishes += 1 }
        defer { observation.cancel() }
        var draft = LetterboxdUsernameDraft(settings: settings)
        let updated = "film_fan"
        draft.commit(to: settings)
        XCTAssertEqual(publishes, 0)
        for character in updated {
            draft.text.append(character)
            XCTAssertEqual(publishes, 0)
            XCTAssertNil(settings.perProfile[key])
        }
        draft.commit(to: settings)
        XCTAssertEqual(publishes, 1)
        XCTAssertEqual(settings.letterboxdUsername, updated)
        draft.commit(to: settings)
        XCTAssertEqual(publishes, 1)
    }

    func testLetterboxdUsernameIsOptionalInOldProfileDocuments() throws {
        let old = try JSONDecoder().decode(ProfileData.self, from: Data("{}".utf8))
        XCTAssertNil(old.letterboxdUsername)
        var profile = old
        profile.letterboxdUsername = "film_fan"
        let stored = try JSONEncoder().encode(profile)
        XCTAssertEqual(try JSONDecoder().decode(ProfileData.self, from: stored).letterboxdUsername, "film_fan")
    }
}

struct ForYouWorkerLifecycleTests {
    @Test func workerStartsWithBackgroundQoSAndThrottledDiskIO() async throws {
        try await withFixture { worker, _ in
            let process = ForYouWorkerProcess.make(executable: worker)
            let output = Pipe()
            process.arguments = ["--resource-policy"]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            #expect(process.qualityOfService == .background)
            try process.run()
            process.waitUntilExit()
            let policy = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
            #expect(process.terminationStatus == 0)
            // Darwin reports process background mode as a flag in getpriority.
            #expect(policy == [1, IOPOL_THROTTLE])
        }
    }

    @Test func runningWorkerExitsAfterItsParentDies() async throws {
        try await withFixture { worker, _ in
            let child = try WorkerParent(worker: worker)
            try #require(await child.waitForExecutable())
            // Keep stdin open so EOF cannot account for the worker's exit.
            try await Task.sleep(for: .seconds(1.2))
            try #require(child.info?.pbi_ppid == UInt32(child.parentPID))
            child.abandon()
            #expect(await waitUntil { child.info == nil })
        }
    }

    @Test func launchReapsOnlyStoppedOrphansFromItsHelperPath() async throws {
        try await withFixture { worker, otherWorker in
            let orphan = try WorkerParent(worker: worker)
            let unrelated = try WorkerParent(worker: otherWorker)
            let owned = try WorkerParent(worker: worker)
            for child in [orphan, unrelated, owned] {
                try #require(await child.waitForExecutable())
                try #require(kill(child.pid, SIGSTOP) == 0)
                try #require(await waitUntil { child.info?.pbi_status == UInt32(SSTOP) })
            }
            orphan.abandon()
            unrelated.abandon()
            try #require(await waitUntil {
                orphan.info?.pbi_ppid == 1 && unrelated.info?.pbi_ppid == 1
            })

            ForYouWorkerOrphans.reap(at: worker)

            #expect(await waitUntil { orphan.info == nil })
            #expect(unrelated.info?.pbi_status == UInt32(SSTOP) && unrelated.info?.pbi_ppid == 1)
            #expect(owned.info?.pbi_status == UInt32(SSTOP) && owned.info?.pbi_ppid == UInt32(owned.parentPID))
        }
    }

    private func withFixture(_ run: (URL, URL) async throws -> Void) async throws {
        let products = Bundle(for: ForYouRecsTests.self).bundleURL.deletingLastPathComponent()
        let helper = products.appendingPathComponent("fastio-recs-worker")
        let root = products.appendingPathComponent("recs-worker-fixture-\(UUID())")
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        func copy(to bundleName: String) throws -> URL {
            let folder = root.appendingPathComponent("\(bundleName).app/Contents/Helpers", isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(helper.lastPathComponent)
            try files.copyItem(at: helper, to: copy)
            return copy.resolvingSymlinksInPath()
        }
        try await run(copy(to: "Fastio"), copy(to: "Other"))
    }
}

private final class WorkerParent {
    private let parent = Process()
    private let stdin = Pipe()
    private let worker: URL
    let pid: pid_t
    var parentPID: pid_t { parent.processIdentifier }
    var info: proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    init(worker: URL) throws {
        self.worker = worker
        let output = Pipe()
        parent.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        // A separate session keeps the deliberately stopped child in place when its parent exits.
        parent.arguments = ["-e", """
            use POSIX qw(setsid);
            my $pid = fork();
            die "fork: $!" unless defined $pid;
            if (!$pid) {
                setsid() or die "setsid: $!";
                open STDOUT, '>', '/dev/null' or die "stdout: $!";
                exec $ARGV[0] or die "exec: $!";
            }
            print "$pid\n";
            close STDOUT;
            waitpid($pid, 0);
            """, worker.path]
        parent.standardInput = stdin
        parent.standardOutput = output
        parent.standardError = FileHandle.nullDevice
        try parent.run()
        let outputData = output.fileHandleForReading.readDataToEndOfFile()
        guard let pid = pid_t(String(decoding: outputData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1 else {
            parent.waitUntilExit()
            throw CocoaError(.executableLoad)
        }
        self.pid = pid
    }

    deinit {
        if isWorker { kill(pid, SIGKILL) }
        if parent.isRunning { abandon() }
    }

    func abandon() {
        if parent.isRunning { kill(parentPID, SIGKILL) }
        parent.waitUntilExit()
    }

    func waitForExecutable() async -> Bool { await waitUntil { self.isWorker } }

    private var isWorker: Bool {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return path.withUnsafeMutableBufferPointer { buffer in
            guard let start = buffer.baseAddress,
                  proc_pidpath(pid, start, UInt32(buffer.count)) > 0 else { return false }
            return worker.withUnsafeFileSystemRepresentation { expected in
                guard let expected else { return false }
                return strcmp(start, expected) == 0
            }
        }
    }
}

private func waitUntil(_ condition: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(5)
    while !condition() {
        guard clock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return true
}
