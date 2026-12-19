import Darwin
import XCTest
@testable import Fastio

/// Only deliberate viewer changes count as track switches for For You:
/// never the selector's own writes, mpv's initial pick, or a new file's tracks.
final class TrackUserChangeClassificationTests: XCTestCase {
    private let tracks = [
        MpvTrack(id: 1, kind: .audio, lang: "hin", title: "Hindi", isDefault: true),
        MpvTrack(id: 2, kind: .audio, lang: "tel", title: "Telugu"),
        MpvTrack(id: 3, kind: .audio, lang: "eng", title: "English"),
        MpvTrack(id: 1, kind: .sub, lang: "eng", title: "English")
    ]
    private let preferences = TrackLanguagePreferences(audio: ["te", "en"], subtitles: ["en"])

    func testAutomaticPicksAndEchoesAreNotUserChanges() {
        var state = TrackSelectionState(preferences: preferences, remembering: false)
        _ = state.loaded(nil)
        _ = state.receive(.tracks(tracks)); XCTAssertNil(state.userChange)
        _ = state.receive(.audio("1")); XCTAssertNil(state.userChange, "mpv's initial pick")
        XCTAssertEqual(state.receive(.subtitle("no")), [.set("aid", "2"), .set("sid", "1")])
        XCTAssertNil(state.userChange)
        _ = state.receive(.audio("1")); XCTAssertNil(state.userChange, "stale value before our echo")
        _ = state.receive(.audio("2")); XCTAssertNil(state.userChange, "our own write echoed")
        _ = state.receive(.subtitle("1")); XCTAssertNil(state.userChange)
    }

    func testViewerChangesAreClassifiedEvenWhenNotRemembered() {
        var state = TrackSelectionState(preferences: preferences, remembering: false)
        _ = state.loaded(nil)
        _ = state.receive(.audio("2")); _ = state.receive(.subtitle("1")); _ = state.receive(.tracks(tracks))
        XCTAssertNil(state.userChange, "mpv already matched: no write and no change")
        XCTAssertEqual(state.receive(.audio("3")), [], "movies do not remember")
        XCTAssertEqual(state.userChange, .audio)
        _ = state.receive(.audio("3")); XCTAssertNil(state.userChange, "a repeated value is not another switch")
        _ = state.receive(.subtitle("no")); XCTAssertEqual(state.userChange, .sub)
        _ = state.receive(.audio("no")); XCTAssertEqual(state.userChange, .audio, "turning audio off is still a switch")
        _ = state.receive(.tracks(tracks)); XCTAssertNil(state.userChange)
    }

    func testANewFilesTracksAfterASourceSwitchAreNotUserChanges() {
        var state = TrackSelectionState(preferences: preferences, remembering: false)
        _ = state.loaded(nil)
        _ = state.receive(.audio("2")); _ = state.receive(.subtitle("1")); _ = state.receive(.tracks(tracks))
        _ = state.receive(.fileEnded)
        _ = state.receive(.audio("1")); XCTAssertNil(state.userChange, "the pick's own default before re-apply")
        _ = state.receive(.subtitle("no")); XCTAssertNil(state.userChange)
        _ = state.receive(.tracks(tracks)); XCTAssertNil(state.userChange)
    }

    @MainActor
    func testDetachedSelectorDoesNotClaimClassification() {
        let selector = TrackAutoSelector()
        XCTAssertFalse(selector.classifiesChanges, "raw aid/sid keep counting when no selector observes")
    }
}

/// Deleting a profile removes only that profile's remembered track choices.
final class ProfileRemovalTrackMemoryTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("fastio-profile-removal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func folder(_ profile: UUID) -> URL {
        directory.appendingPathComponent("profiles", isDirectory: true).appendingPathComponent(profile.uuidString, isDirectory: true)
    }

    func testRemovedProfileLosesItsChoicesRefusesLateWritesAndKeepsOtherFiles() async throws {
        let gone = UUID(), kept = UUID(), shared = UUID()
        let english = TrackDescriptor(language: "en")
        let memory = TrackChoiceMemory(directory: directory)
        await memory.record(.audio(english), itemID: "show", season: 1, profileID: gone)
        await memory.record(.audio(english), itemID: "show", season: 1, profileID: kept)
        await memory.record(.audio(english), itemID: "show", season: 1, profileID: shared)
        // Another store's file in the shared profile's folder must survive.
        let other = folder(shared).appendingPathComponent("stream-sources.json")
        try Data("{}".utf8).write(to: other)

        await memory.profileRemoved(gone)
        await memory.profileRemoved(shared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder(gone).path), "an emptied folder goes")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "another store's file is never removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder(shared).appendingPathComponent("track-choices.json").path))

        // A session that started on the deleted profile records late.
        await memory.record(.subtitlesOff, itemID: "show", season: 1, profileID: gone)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder(gone).path), "a late write never recreates it")
        let late = await memory.remembered(itemID: "show", season: 1, profileID: gone)
        XCTAssertNil(late)

        let survivor = await TrackChoiceMemory(directory: directory).remembered(itemID: "show", season: 1, profileID: kept)
        XCTAssertEqual(survivor?.audio, english, "other profiles are untouched")
    }

    func testForgetActionStillAllowsNewChoices() async {
        let profile = UUID()
        let memory = TrackChoiceMemory(directory: directory)
        await memory.record(.subtitlesOff, itemID: "show", season: 1, profileID: profile)
        await memory.forgetAll(profileID: profile)
        await memory.record(.subtitlesOff, itemID: "show", season: 1, profileID: profile)
        let count = await memory.count(profileID: profile)
        XCTAssertEqual(count, 1, "Forget is not a deletion: the profile keeps remembering")
    }
}

/// The embedded mpv's IPC socket is removed on stop only while it is still
/// the exact socket that player created.
final class EmbeddedSocketOwnershipTests: XCTestCase {
    private var directory: URL!
    private var descriptors: [Int32] = []

    override func setUpWithError() throws {
        // sun_path holds 104 bytes: keep the path short.
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fs-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        descriptors.forEach { Darwin.close($0) }
        try? FileManager.default.removeItem(at: directory)
    }

    private func bindSocket(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        try XCTSkipIf(path.utf8.count >= capacity, "temporary path too long for a unix socket")
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            path.withCString { source in
                _ = strncpy(raw.baseAddress!.assumingMemoryBound(to: CChar.self), source, capacity - 1)
            }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        listen(fd, 1)
        descriptors.append(fd)
        return fd
    }

    func testOnlyTheSocketThisPlayerBoundIsRemoved() throws {
        let path = directory.appendingPathComponent("e.mpv").path
        _ = try bindSocket(path)
        let first = try XCTUnwrap(IPCSocketIdentity.current(at: path))
        // A later player removes the path and binds its own socket there.
        unlink(path)
        _ = try bindSocket(path)
        let second = try XCTUnwrap(IPCSocketIdentity.current(at: path))
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(first.removeIfCurrent(at: path), "the older player's stop leaves the newer socket alone")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(second.removeIfCurrent(at: path), "the owner's stop removes its own dead socket")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertFalse(second.removeIfCurrent(at: path), "nothing left: a no-op")
    }

    func testARegularFileIsNeverTreatedAsTheSocket() {
        let path = directory.appendingPathComponent("e.mpv").path
        FileManager.default.createFile(atPath: path, contents: Data("x".utf8))
        XCTAssertNil(IPCSocketIdentity.current(at: path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }
}
