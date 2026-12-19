import Foundation
import Testing
@testable import FastioRecs

struct MusicLibraryStoreTests {
    @Test func emptyImportIsDistinctFromNoImport() async throws {
        let store = try RecsStore()
        #expect(try await store.musicSignalCount(profile: "one") == nil)
        try await store.save(music: [], profile: "one")
        #expect(try await store.musicSignalCount(profile: "one") == 0)
        try await store.forgetMusic(profile: "one")
        #expect(try await store.musicSignalCount(profile: "one") == nil)
    }

    @Test func refreshReplacesAndForgetOnlyRemovesThisProfilesMusic() async throws {
        let store = try RecsStore()
        let first = MusicSignal(artist: "First", plays: 2)
        let second = MusicSignal(artist: "Second", plays: 6)
        try await store.recordSessionOpened(profile: "one", session: "local")
        try await store.save(music: [first, second], profile: "one")
        try await store.save(music: [second], profile: "two")
        try await store.save(music: [first], profile: "one")
        #expect(try await store.musicSignalCount(profile: "one") == 1)
        let before = try await store.rankingSnapshot(profile: "one")
        #expect(before.music == [first])

        try await store.forgetMusic(profile: "one")
        try await store.forgetMusic(profile: "one")
        let after = try await store.rankingSnapshot(profile: "one")
        #expect(after.music.isEmpty)
        #expect(after.events.count == 1)
        #expect(try await store.musicSignalCount(profile: "one") == nil)
        #expect(try await store.musicSignalCount(profile: "two") == 1)
        let other = try await store.rankingSnapshot(profile: "two")
        #expect(other.music == [second])
    }
}
