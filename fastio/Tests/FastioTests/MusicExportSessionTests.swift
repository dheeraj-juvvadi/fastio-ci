import FastioRecs
import Foundation
import Testing
@testable import Fastio

@MainActor
struct MusicExportSessionTests {
    @Test func selectionAndReviewNeverSaveOrRequestLibraryAccess() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        let session = fixture.session()
        #expect(!connection.canImport)
        #expect(!session.busy)
        await session.prepare(fixture.file, connection: connection)
        #expect(await session.confirm(connection: connection) == nil)
        #expect(!session.begin(profile: UUID(), connection: connection))
        #expect(fixture.reads == 0)
        #expect(session.begin(profile: fixture.profile, connection: connection))
        #expect(!session.begin(profile: fixture.profile, connection: connection))
        session.cancel()
        #expect(fixture.reads == 0)
        await fixture.preview(session, connection)
        #expect(fixture.reads == 1)
        #expect(session.busy)
        #expect(!FileManager.default.fileExists(atPath: fixture.database.path))
        session.cancel()
        #expect(await session.confirm(connection: connection) == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.database.path))
        #expect(fixture.changes == 0)
        #expect(fixture.permissions == 0)
    }

    @Test func confirmationUsesExactlyTheReviewedSignalsOnce() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        let session = fixture.session()
        await fixture.preview(session, connection)
        guard case .review(let review) = session.phase else { Issue.record("Missing preview"); return }
        fixture.song = 2
        #expect(await session.confirm(connection: connection) == 1)
        #expect(await session.confirm(connection: connection) == nil)
        await #expect(throws: CancellationError.self) { try await connection.saveExport(review) { true } }
        #expect(fixture.reads == 1)
        #expect(!session.busy)
        #expect(try await connection.savedCount(for: fixture.profile) == 1)
        #expect(try await fixture.saved() == [MusicSignal(artist: "Artist 1", plays: 7)])
        #expect(fixture.changes == 1)
        #expect(fixture.permissions == 0)
    }

    @Test func confirmingAfterTheSyntheticFileIsRemovedStillUsesThePreview() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let folder = fixture.database.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let chosen = folder.appendingPathComponent("private-library.xml", isDirectory: false)
        let song = MusicExportFixture.song(51, plays: 8, extra: """
            <key>Name</key><string>Discarded title</string>
            <key>Location</key><string>file:///synthetic/never-open.m4a</string>
            """)
        try MusicExportFixture.library(song).write(to: chosen)
        let connection = fixture.connection()
        let session = MusicExportSession(current: { fixture.owner })
        #expect(session.begin(profile: fixture.profile, connection: connection))
        await session.prepare(chosen, connection: connection)
        guard case .review = session.phase else { Issue.record("Missing local file preview"); return }
        #expect(!FileManager.default.fileExists(atPath: fixture.database.path))
        try FileManager.default.removeItem(at: chosen)
        #expect(await session.confirm(connection: connection) == 1)
        #expect(try await fixture.saved() == [MusicSignal(artist: "Artist 51", plays: 8)])
        #expect(fixture.permissions == 0)
    }

    @Test func failedRefreshPreservesPreviousMusicAndForgetRemainsIndependent() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        let session = fixture.session()
        let first = fixture.profile
        await fixture.preview(session, connection)
        #expect(await session.confirm(connection: connection) == 1)
        fixture.onRead = { throw MusicExportIssue.invalid }
        await fixture.preview(session, connection)
        guard case .failure(.invalid) = session.phase else { Issue.record("Expected invalid XML"); return }
        #expect(await session.confirm(connection: connection) == nil)
        #expect(try await fixture.saved() == [MusicSignal(artist: "Artist 1", plays: 7)])
        fixture.onRead = {}
        fixture.song = 2
        await fixture.preview(session, connection)
        #expect(await session.confirm(connection: connection) == 1)
        #expect(try await fixture.saved() == [MusicSignal(artist: "Artist 2", plays: 7)])
        fixture.profile = UUID()
        fixture.song = 3
        await fixture.preview(session, connection)
        #expect(await session.confirm(connection: connection) == 1)
        try await connection.forget(for: fixture.profile)
        #expect(try await connection.savedCount(for: fixture.profile) == nil)
        fixture.profile = first
        #expect(try await fixture.saved() == [MusicSignal(artist: "Artist 2", plays: 7)])
        #expect(fixture.changes == 4)
        #expect(fixture.permissions == 0)
    }

    @Test func refusesUnknownAccountAndDetectsSignInDuringSelection() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        let session = fixture.session()
        fixture.auth = .loading
        #expect(!session.begin(profile: fixture.profile, connection: connection))
        fixture.auth = .authenticated(userId: "", email: nil, isAnonymous: false)
        #expect(!session.begin(profile: fixture.profile, connection: connection))
        fixture.auth = .unauthenticated
        #expect(session.begin(profile: fixture.profile, connection: connection))
        fixture.auth = .authenticated(userId: "local-A", email: nil, isAnonymous: true)
        await session.prepare(fixture.file, connection: connection)
        #expect(fixture.reads == 0)
        #expect(await session.confirm(connection: connection) == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.database.path))
    }

    @Test func accountSwitchDuringReadOrBeforeConfirmationDiscardsTheImport() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        let session = fixture.session()
        fixture.auth = .authenticated(userId: "local-A", email: nil, isAnonymous: false)
        fixture.onRead = { [weak fixture] in fixture?.auth = .authenticated(userId: "local-B", email: nil, isAnonymous: false) }
        await fixture.preview(session, connection)
        #expect(!session.busy)
        #expect(await session.confirm(connection: connection) == nil)
        fixture.onRead = {}
        await fixture.preview(session, connection)
        fixture.auth = .unauthenticated
        #expect(await session.confirm(connection: connection) == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.database.path))
        #expect(fixture.changes == 0)
    }

    @Test func profileGenerationChangeInvalidatesReviewEvenAfterSwitchingBack() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        let session = fixture.session()
        fixture.onRead = { [weak fixture] in fixture?.generation += 1 }
        await fixture.preview(session, connection)
        #expect(!session.busy)
        fixture.onRead = {}
        await fixture.preview(session, connection)
        fixture.profile = UUID()
        #expect(await session.confirm(connection: connection) == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.database.path))
    }

    @Test func rechecksOwnerAfterOpeningTheStore() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        let session = fixture.session()
        await fixture.preview(session, connection)
        fixture.onOpen = { [weak fixture] in fixture?.auth = .authenticated(userId: "local-B", email: nil, isAnonymous: false) }
        #expect(await session.confirm(connection: connection) == nil)
        #expect(try await fixture.saved().isEmpty)
        #expect(fixture.changes == 0)
    }

    @Test func forgetDeletionAndAnotherSaveEachInvalidateAnOpenReview() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        let first = fixture.session()
        let other = fixture.session()
        await fixture.preview(first, connection)
        try await connection.forget(for: fixture.profile)
        #expect(await first.confirm(connection: connection) == nil)
        await fixture.preview(first, connection)
        await connection.profileRemoved(fixture.profile)
        #expect(await first.confirm(connection: connection) == nil)
        await fixture.preview(first, connection)
        fixture.song = 2
        await fixture.preview(other, connection)
        #expect(await other.confirm(connection: connection) == 1)
        #expect(await first.confirm(connection: connection) == nil)
        #expect(try await fixture.saved() == [MusicSignal(artist: "Artist 2", plays: 7)])
        await connection.profileRemoved(fixture.profile)
        #expect(try await connection.savedCount(for: fixture.profile) == nil)
        #expect(fixture.permissions == 0)
    }

    @Test func staleReadCannotOverwriteANewerSelection() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let connection = fixture.connection()
        let session = fixture.session()
        fixture.onRead = { [weak fixture, weak session] in
            guard let fixture, let session else { return }
            session.cancel()
            fixture.song = 42
            fixture.onRead = {}
            await fixture.preview(session, connection)
        }
        await fixture.preview(session, connection)
        #expect(fixture.reads == 2)
        #expect(await session.confirm(connection: connection) == 1)
        #expect(try await fixture.saved() == [MusicSignal(artist: "Artist 42", plays: 7)])
    }

    private struct UnusedSource: MusicSignalSource {
        func signals() async throws -> [MusicSignal] {
            Issue.record("File imports must never call the library source")
            return []
        }
    }

    @MainActor private final class Fixture {
        let database = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("recs.sqlite", isDirectory: false)
        let file = URL(fileURLWithPath: "/synthetic/Library.xml", isDirectory: false)
        var profile = UUID()
        var generation = 1
        var auth: AuthState = .unauthenticated
        var reads = 0
        var changes = 0
        var permissions = 0
        var song = 1
        var onRead: @MainActor () async throws -> Void = {}
        var onOpen: @MainActor () -> Void = {}

        func connection() -> MusicLibraryConnection {
            let access = MusicLibraryConnection.Access(enabled: false, status: {
                self.permissions += 1
                return .denied
            }, request: {
                self.permissions += 1
                return .denied
            }, source: UnusedSource())
            return MusicLibraryConnection(access: access, activeProfile: { self.profile }, databaseURL: {
                self.onOpen()
                return self.database
            }, didChange: { self.changes += 1 })
        }

        var owner: MusicExportOwner? {
            MusicExportOwner(owner: StremioImportOwner(id: profile, generation: generation), auth: auth)
        }

        func session() -> MusicExportSession {
            MusicExportSession(current: { self.owner }, read: { _ in
                self.reads += 1
                let result = try MusicExportFixture.preview(self.song)
                try await self.onRead()
                return result
            })
        }

        func preview(_ session: MusicExportSession, _ connection: MusicLibraryConnection) async {
            #expect(session.begin(profile: profile, connection: connection))
            await session.prepare(file, connection: connection)
        }

        func saved() async throws -> [MusicSignal] {
            let store = try RecsStore(at: database)
            return try await store.rankingSnapshot(profile: profile.uuidString.lowercased()).music
        }

        func cleanup() { try? FileManager.default.removeItem(at: database.deletingLastPathComponent()) }
    }
}
