import FastioRecs
import Foundation
import MusicKit
import Testing
@testable import Fastio

@MainActor
struct MusicLibraryConnectionTests {
    private typealias Problem = MusicLibraryConnection.Problem

    @Test func requiresAnExplicitlyEnabledPublisherBuildWithUsageText() {
        typealias Access = MusicLibraryConnection.Access
        let info: [String: Any] = [
            "FastioMusicKitEnabled": true,
            "CFBundleIdentifier": "com.fastio.app",
            "NSAppleMusicUsageDescription": "Use a local fixture.",
            "FastioPublisherTeamID": "ABCDEFGHIJ"
        ]
        for key in info.keys {
            var incomplete = info
            incomplete[key] = nil
            #expect(!Access.configured(incomplete) { _ in true })
        }
        var blank = info
        blank["NSAppleMusicUsageDescription"] = " \n"
        #expect(!Access.configured(blank) { _ in true })
        #expect(!Access.configured(info) { _ in false })
        #expect(Access.configured(info) { $0 == "ABCDEFGHIJ" })
    }

    @Test func openingSettingsAndBlockedImportsDoNotTouchMusicKit() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let owner = fixture.active
        let connection = fixture.connection(enabled: false)
        #expect(try await connection.savedCount(for: owner) == nil)
        await #expect(throws: Problem.disabled) { try await connection.importLibrary(for: owner) }
        #expect(fixture.checks == 0)
        #expect(fixture.prompts == 0)
        #expect(fixture.reads == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
    }

    @Test func deniedAndRestrictedUsersNeverReachTheSource() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        let owner = fixture.active
        fixture.answer = .denied
        await #expect(throws: Problem.denied) { try await connection.importLibrary(for: owner) }
        await #expect(throws: Problem.denied) { try await connection.importLibrary(for: owner) }
        fixture.status = .restricted
        await #expect(throws: Problem.restricted) { try await connection.importLibrary(for: owner) }
        #expect(fixture.reads == 0)
        #expect(fixture.prompts == 1)
        #expect(fixture.changes == 0)
        #expect(try await connection.savedCount(for: owner) == nil)
    }

    @Test func onlyExplicitImportsReadAndEachProfileCanForgetInAGatedBuild() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let owner = fixture.active
        let connection = fixture.connection()
        #expect(try await connection.savedCount(for: owner) == nil)
        #expect(fixture.checks == 0)
        #expect(try await connection.importLibrary(for: owner) == 1)
        #expect(try await connection.savedCount(for: owner) == 1)
        let store = try RecsStore(at: fixture.file)
        let snapshot = try await store.rankingSnapshot(profile: owner.uuidString.lowercased())
        #expect(snapshot.music == fixture.songs)
        let other = UUID()
        fixture.active = other
        await #expect(throws: CancellationError.self) { try await connection.forget(for: owner) }
        #expect(try await connection.savedCount(for: other) == nil)
        fixture.songs = []
        #expect(try await connection.importLibrary(for: other) == 0)
        let gated = fixture.connection(enabled: false)
        #expect(try await gated.savedCount(for: other) == 0)
        try await gated.forget(for: other)
        #expect(try await gated.savedCount(for: other) == nil)
        fixture.active = owner
        #expect(try await gated.savedCount(for: owner) == 1)
        try await gated.forget(for: owner)
        #expect(try await gated.savedCount(for: owner) == nil)
        #expect(fixture.reads == 2)
        #expect(fixture.prompts == 1)
        #expect(fixture.changes == 4)
    }

    @Test func switchingDuringThePromptOrReadDiscardsTheResult() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let owner = fixture.active
        let connection = fixture.connection()
        fixture.onRequest = { [weak fixture] in fixture?.active = UUID() }
        await #expect(throws: CancellationError.self) { try await connection.importLibrary(for: owner) }
        #expect(fixture.reads == 0)
        fixture.active = owner
        fixture.onRead = { [weak fixture] in fixture?.active = UUID() }
        await #expect(throws: CancellationError.self) { try await connection.importLibrary(for: owner) }
        #expect(fixture.reads == 1)
        #expect(fixture.changes == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
    }

    @Test func failedRefreshDoesNotReplaceASavedImport() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let owner = fixture.active
        let connection = fixture.connection()
        #expect(try await connection.importLibrary(for: owner) == 1)
        fixture.songs = []
        fixture.onRead = { throw CocoaError(.fileReadUnknown) }
        await #expect(throws: Problem.readFailed) { try await connection.importLibrary(for: owner) }
        fixture.onRead = { [weak fixture] in fixture?.status = .denied }
        await #expect(throws: Problem.denied) { try await connection.importLibrary(for: owner) }
        #expect(try await connection.savedCount(for: owner) == 1)
        #expect(fixture.changes == 1)
    }

    @Test func profileRemovalInvalidatesAnInFlightRefresh() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let owner = fixture.active
        let connection = fixture.connection()
        #expect(try await connection.importLibrary(for: owner) == 1)
        fixture.onRead = { [weak connection] in await connection?.profileRemoved(owner) }
        await #expect(throws: CancellationError.self) { try await connection.importLibrary(for: owner) }
        #expect(try await connection.savedCount(for: owner) == nil)
        #expect(fixture.changes == 1)
    }

    private struct Source: MusicSignalSource {
        let read: @MainActor @Sendable () async throws -> [MusicSignal]
        func signals() async throws -> [MusicSignal] { try await read() }
    }

    @MainActor private final class Fixture {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("recs.sqlite")
        var active = UUID()
        var status: MusicAuthorization.Status = .notDetermined
        var answer: MusicAuthorization.Status = .authorized
        var songs = [MusicSignal(artist: "Fixture", album: "Score", plays: 4)]
        var checks = 0
        var prompts = 0
        var reads = 0
        var changes = 0
        var onRequest: () -> Void = {}
        var onRead: () async throws -> Void = {}

        func connection(enabled: Bool = true) -> MusicLibraryConnection {
            let access = MusicLibraryConnection.Access(enabled: enabled, status: {
                self.checks += 1
                return self.status
            }, request: {
                self.prompts += 1
                self.onRequest()
                self.status = self.answer
                return self.answer
            }, source: Source {
                self.reads += 1
                try await self.onRead()
                return self.songs
            })
            return MusicLibraryConnection(access: access, activeProfile: { self.active },
                                          databaseURL: { self.file }, didChange: { self.changes += 1 })
        }

        func cleanup() { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    }
}
