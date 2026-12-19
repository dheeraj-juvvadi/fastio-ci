import Foundation
import Testing
@testable import FastioRecs

struct TasteSnapshotTests {
    @Test func readsOnlyTheSelectedProfilesEventsTitlesAndControls() async throws {
        let store = try RecsStore()
        let film = Title(id: TitleID(.movie, 10), name: "A")
        let show = Title(id: TitleID(.tv, 10), name: "B")
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        try await store.save(titles: [film, show], trends: [
            Trend(title: show.id, source: "fixture", date: now, strength: 1)
        ])
        try await store.record([
            Event(key: "a1", profile: "one", title: film.id, date: now, source: .app, signal: .finish),
            Event(key: "b1", profile: "two", title: show.id, date: now, source: .app, signal: .finish)
        ])
        try await store.updateTaste(profile: "one", person: 7, action: .pin)
        try await store.updateTaste(profile: "two", person: 7, action: .mute)
        try await store.save(music: [MusicSignal(artist: "Unrelated", plays: 3)], profile: "one")

        let first = try await store.tasteSnapshot(profile: "one")
        #expect(first.titles.count == 1)
        #expect(first.titles[film.id]?.name == "A")
        #expect(first.events.map(\.key) == ["a1"])
        #expect(first.controls.pinnedPeople == [7])
        #expect(first.controls.mutedPeople.isEmpty)
        #expect(first.music.isEmpty)
        #expect(first.trends.isEmpty)
        #expect(first.communities.isEmpty)
        let empty = try await store.tasteSnapshot(profile: "new")
        #expect(empty.events.isEmpty)
        #expect(empty.titles.isEmpty)
        #expect(empty.controls.pinnedPeople.isEmpty)
    }
}
