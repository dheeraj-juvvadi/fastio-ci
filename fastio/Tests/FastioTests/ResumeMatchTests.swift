import Foundation
import XCTest
@testable import Fastio

private enum ResumeMatchFixtures {
    static let time = Date(timeIntervalSince1970: 1_700_000_000)

    static func row(position: Double = 960, duration: Double = 3600) -> WatchHistoryEntry {
        WatchHistoryEntry(id: "movie-id", itemID: "movie-id", mediaType: "movie", title: "Private name",
                          positionSeconds: position, durationSeconds: duration, updatedAt: time)
    }

    static func key(_ profile: UUID, copy: String, item: String = "movie-id", type: MediaType = .movie,
                    season: Int? = nil, episode: Int? = nil) -> ResumeMatchKey? {
        guard let source = SeekAudioInput(url: URL(fileURLWithPath: "/fixture/\(copy).mkv"), cacheKey: nil) else { return nil }
        return ResumeMatchKey(profile: profile, item: item, type: type, season: season, episode: episode, input: source)
    }

    static func words(_ count: Int, seed: UInt64) -> [UInt32] {
        var state = seed
        return (0..<count).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt32(truncatingIfNeeded: state >> 32)
        }
    }

    static var print: ResumeMatchPrint {
        ResumeMatchPrint(reference: words(42, seed: 19), confirmation: words(18, seed: 57))
    }

    /// A deterministic, changing series of chords. No media files or devices.
    static func clip(_ seed: UInt64, rate: Int = 11025) throws -> Data {
        let notes = words(90, seed: seed).map { 100.0 + Double($0 % 2700) }
        var pcm = Data(capacity: rate * 6)
        for i in 0..<(rate * 3) {
            let frequency = 3 * ((i * 7) / rate)
            let t = 2 * Double.pi * Double(i) / Double(rate)
            var wave = 0.0
            for voice in 0..<3 { wave += sin(notes[frequency + voice] * t) }
            let value = Int16(wave * 7000)
            pcm.append(UInt8(truncatingIfNeeded: value))
            pcm.append(UInt8(truncatingIfNeeded: value >> 8))
        }
        return try XCTUnwrap(SeekAudioReader.wave(pcm, rate: rate))
    }
}

final class ResumeMatchTests: XCTestCase {
    private typealias Fixtures = ResumeMatchFixtures

    func testExactTitleEpisodeAndProfileIdentity() throws {
        let profile = UUID()
        let film = try XCTUnwrap(Fixtures.key(profile, copy: "old"))
        let other = try XCTUnwrap(Fixtures.key(profile, copy: "alternate"))
        XCTAssertEqual(film.media, other.media)
        XCTAssertNotEqual(film.copy, other.copy)
        XCTAssertNotEqual(film.media, Fixtures.key(UUID(), copy: "old")?.media)
        XCTAssertNotEqual(film.media, Fixtures.key(profile, copy: "old", item: "different")?.media)
        let one = try XCTUnwrap(Fixtures.key(profile, copy: "old", type: .series, season: 1, episode: 2))
        XCTAssertNotEqual(film.media, one.media)
        XCTAssertNotEqual(one.media, Fixtures.key(profile, copy: "old", type: .series, season: 1, episode: 3)?.media)
        XCTAssertNotEqual(one.media, Fixtures.key(profile, copy: "old", type: .series, season: 2, episode: 2)?.media)
        XCTAssertNil(Fixtures.key(profile, copy: "old", item: " "))
        XCTAssertNil(Fixtures.key(profile, copy: "old", type: .series, season: 1))
        XCTAssertNil(Fixtures.key(profile, copy: "old", type: .movie, season: 1, episode: 2))
        XCTAssertNil(Fixtures.key(profile, copy: "old", type: .channel))
    }

    func testHistoryGuardsIntrosCreditsCompletionAndKnownSegments() throws {
        var row = Fixtures.row()
        XCTAssertNotNil(ResumeMatchProgress(entry: row, requested: 960))
        XCTAssertNil(ResumeMatchProgress(entry: row, requested: 950))
        XCTAssertNil(ResumeMatchProgress(entry: row, requested: .nan))
        XCTAssertNil(ResumeMatchProgress(entry: Fixtures.row(position: 60), requested: 60))
        XCTAssertNil(ResumeMatchProgress(entry: Fixtures.row(position: 1150, duration: 1300), requested: 1150))
        XCTAssertNil(ResumeMatchProgress(entry: Fixtures.row(position: 3300), requested: 3300))
        let recap = SkipSegment(start: 972, end: 1050, kind: "recap", provider: "fixture")
        XCTAssertFalse(ResumeMatchProgress.interior(960, duration: 3600, excluding: [recap]))
        XCTAssertTrue(ResumeMatchProgress.interior(1200, duration: 3600, excluding: [recap]))
        row.watched = true
        XCTAssertNil(ResumeMatchProgress(entry: row, requested: 960))
        row.watched = false
        row.remoteProgressPercent = 25
        XCTAssertNil(ResumeMatchProgress(entry: row, requested: 960))
    }

    func testRejectsSilenceRepetitionAndAmbiguousOffsets() throws {
        let reference = Fixtures.print.reference
        XCTAssertTrue(Fixtures.print.usable)
        XCTAssertFalse(ResumeMatchAudio.distinct([UInt32](repeating: 0, count: 42)))
        XCTAssertFalse(ResumeMatchAudio.distinct([UInt32](repeating: 73, count: 42)))
        XCTAssertFalse(ResumeMatchPrint(reference: reference, confirmation: Array(reference.prefix(18))).usable)
        let snippet = Array(reference.prefix(18))
        let repeated = snippet + Array(reference.suffix(6)) + snippet
        XCTAssertNil(ResumeMatchAudio.unique(ResumeMatchAudio.candidates(repeated, sample: snippet, start: 0)))
        let unrelated = Fixtures.words(18, seed: 93)
        XCTAssertNil(ResumeMatchAudio.unique(ResumeMatchAudio.candidates(reference, sample: unrelated, start: 0)))
        let close = snippet.map { $0 ^ 0x401 }
        let offset = ResumeMatchAudio.unique(ResumeMatchAudio.candidates(reference, sample: close, start: 1.5))
        XCTAssertEqual(try XCTUnwrap(offset), 1.5, accuracy: 0.001)
        XCTAssertNil(ResumeMatchAudio.unique([.init(offset: 4, cost: 1), .init(offset: -4, cost: 2)]))
        XCTAssertNil(ResumeMatchAudio.unique([.init(offset: 4, cost: 0), .init(offset: -4, cost: 3.5)]))
    }

    func testResamplingAndMalformedWaveRejection() throws {
        for rate in [8000, 11025, 44100, 48000] {
            let wave = try Fixtures.clip(42, rate: rate)
            let samples = try XCTUnwrap(ResumeMatchAudio.samples(wave))
            XCTAssertEqual(samples.count, 3 * Int(AudioFingerprint.sampleRate))
            XCTAssertTrue(samples.allSatisfy { $0.isFinite && abs($0) <= 1 })
            XCTAssertNil(ResumeMatchAudio.samples(wave.dropLast(2)))
            var stereo = wave
            stereo[22] = 2
            XCTAssertNil(ResumeMatchAudio.samples(stereo))
        }
    }

    func testTwoIndependentWindowsConfirmBothDirectionsAndRejectMissingOrWrongEvidence() async throws {
        let first = try Fixtures.clip(11), next = try Fixtures.clip(12), proof = try Fixtures.clip(88)
        let quiet = try XCTUnwrap(SeekAudioReader.wave(Data(count: 3 * 11025 * 2), rate: 11025))
        let capture = await ResumeMatchAudio.capture(at: 960) { start in
            switch start {
            case 962.5: return first
            case 965.5: return next
            case 974: return proof
            default: XCTFail("Unexpected audio read"); return nil
            }
        }
        let print = try XCTUnwrap(capture)
        for shift in [1.5, -2.5, 5.5, 18.5] {
            let delta = await ResumeMatchAudio.offset(print, at: 960, durationHint: shift == 18.5 ? 17 : nil) { time in
                if abs(time - (962.5 + shift)) < 0.001 { return first }
                if abs(time - (974 + shift)) < 0.001 { return proof }
                return quiet
            }
            XCTAssertEqual(try XCTUnwrap(delta), shift, accuracy: 0.01)
        }
        let missing = await ResumeMatchAudio.offset(print, at: 960, durationHint: nil) { _ in nil }
        XCTAssertNil(missing)
        let changed = await ResumeMatchAudio.offset(print, at: 960, durationHint: nil) { time in
            time == 964 ? first : quiet
        }
        XCTAssertNil(changed)
        let ambiguous = await ResumeMatchAudio.offset(print, at: 960, durationHint: nil) { time in
            time == 964 || time == 968 ? first : quiet
        }
        XCTAssertNil(ambiguous)
        let hintOnly = await ResumeMatchAudio.offset(print, at: 960, durationHint: 34) { _ in quiet }
        XCTAssertNil(hintOnly)
    }

    func testPrivateStoreSurvivesRestartExpiresAndPurgesRemovedProfile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = UUID()
        let original = try XCTUnwrap(Fixtures.key(profile, copy: "secret-file-name"))
        let alternate = try XCTUnwrap(Fixtures.key(profile, copy: "alternate"))
        let point = try XCTUnwrap(ResumeMatchProgress(entry: Fixtures.row(), requested: 960))
        let store = ResumeMatchStore(directory: root, now: { Fixtures.time })
        let saved = await store.save(Fixtures.print, for: original, progress: point)
        XCTAssertTrue(saved)
        let file = root.appendingPathComponent("profiles/\(profile.uuidString)/resume-match-v1.plist")
        let bytes = try Data(contentsOf: file)
        XCTAssertLessThan(bytes.count, 4096)
        for privateText in ["secret-file-name", "movie-id", "Private name", "RIFF"] {
            XCTAssertNil(bytes.range(of: Data(privateText.utf8)))
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let reopened = ResumeMatchStore(directory: root, now: { Fixtures.time })
        let result = await reopened.previous(for: alternate, progress: point)
        XCTAssertEqual(result, Fixtures.print)
        let same = await reopened.previous(for: original, progress: point)
        XCTAssertNil(same)
        var updated = Fixtures.row()
        updated.updatedAt.addTimeInterval(1)
        let stalePoint = try XCTUnwrap(ResumeMatchProgress(entry: updated, requested: 960))
        let stale = await reopened.previous(for: alternate, progress: stalePoint)
        XCTAssertNil(stale)
        let otherProfile = try XCTUnwrap(Fixtures.key(UUID(), copy: "alternate"))
        let wrong = await reopened.previous(for: otherProfile, progress: point)
        XCTAssertNil(wrong)
        let expired = ResumeMatchStore(directory: root, now: { Fixtures.time.addingTimeInterval(ResumeMatchStore.lifetime) })
        let agedOut = await expired.previous(for: alternate, progress: point)
        XCTAssertNil(agedOut)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let savedAgain = await store.save(Fixtures.print, for: original, progress: point)
        XCTAssertTrue(savedAgain)
        await store.profileRemoved(profile)
        let late = await store.save(Fixtures.print, for: original, progress: point)
        XCTAssertFalse(late)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}

@MainActor
final class ResumeMatchSessionTests: XCTestCase {
    private typealias Fixtures = ResumeMatchFixtures

    func testAutomaticWrongProfileStartOverSameFileAndRetiredPlayerDoNotRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = UUID()
        let key = try XCTUnwrap(Fixtures.key(profile, copy: "old"))
        let point = try XCTUnwrap(ResumeMatchProgress(entry: Fixtures.row(), requested: 960))
        let store = ResumeMatchStore(directory: root, now: { Fixtures.time })
        let saved = await store.save(Fixtures.print, for: key, progress: point)
        XCTAssertTrue(saved)
        let other = try XCTUnwrap(Fixtures.key(profile, copy: "alternate"))
        func session(_ key: ResumeMatchKey) -> ResumeMatchSession {
            ResumeMatchSession(key: key, durationHint: nil, store: store, read: { _ in
                XCTFail("Ineligible source reached the decoder")
                return nil
            }, current: { true }, history: { Fixtures.row() })
        }
        let automatic = await session(other).adjusted(960, explicitlySelectedBy: nil)
        let wrongProfile = await session(other).adjusted(960, explicitlySelectedBy: UUID())
        let startOver = await session(other).adjusted(0, explicitlySelectedBy: profile)
        let same = await session(key).adjusted(960, explicitlySelectedBy: profile)
        let retired = session(other)
        retired.retire()
        let late = await retired.adjusted(960, explicitlySelectedBy: profile)
        XCTAssertEqual([automatic, wrongProfile, startOver, same, late], [960, 960, 0, 960, 960])
    }

    func testRetiringInFlightPlaybackPreservesPositionAndPreventsRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = UUID()
        let original = try XCTUnwrap(Fixtures.key(profile, copy: "old"))
        let other = try XCTUnwrap(Fixtures.key(profile, copy: "alternate"))
        let point = try XCTUnwrap(ResumeMatchProgress(entry: Fixtures.row(), requested: 960))
        let store = ResumeMatchStore(directory: root, now: { Fixtures.time })
        let saved = await store.save(Fixtures.print, for: original, progress: point)
        XCTAssertTrue(saved)
        let started = expectation(description: "Explicit alternate reached a local read")
        let cancelled = expectation(description: "Profile retirement cancelled the read")
        let session = ResumeMatchSession(key: other, durationHint: nil, store: store, read: { _ in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(5)) } catch { cancelled.fulfill() }
            return nil
        }, current: { true }, history: { Fixtures.row() })
        let result = Task { await session.adjusted(960, explicitlySelectedBy: profile) }
        await fulfillment(of: [started], timeout: 2)
        session.retire()
        let originalTime = await result.value
        let retry = await session.adjusted(960, explicitlySelectedBy: profile)
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertEqual(originalTime, 960)
        XCTAssertEqual(retry, 960)
    }

    func testDeadlineAndCancellationSuppressLateResults() async {
        let deadline = ResumeMatchDeadline<Double>()
        let timedOut = await deadline.run(for: .milliseconds(30)) {
            try? await Task.sleep(for: .seconds(5))
            return 15
        }
        XCTAssertNil(timedOut)
        let started = expectation(description: "Decoder started")
        let task = Task {
            await deadline.run(for: .seconds(5)) {
                started.fulfill()
                try? await Task.sleep(for: .seconds(5))
                return 20
            }
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        let cancelled = await task.value
        XCTAssertNil(cancelled)
    }
}
