import Foundation
import Testing
@testable import Fastio

/// Exercise the persisted launch and restore paths without redirecting the
/// live stores or making requests to a backend.
@MainActor
struct ProfileLaunchContinuityTests {
    private let owner = "fixture-owner"
    private let backend = "fixture-backend"

    private func accountRows() async throws -> [RestoredProfileResources] {
        let payload = Data(#"""
        [
          {"profile_index":2,"user_id":"fixture-owner","name":"Second"},
          {"profile_index":1,"user_id":"fixture-owner","name":"First"}
        ]
        """#.utf8)
        let profiles = try JSONDecoder().decode([RemoteProfile].self, from: payload)
        let sorted = try ProfileRestore.validatedProfiles(profiles, owner: owner)
        let source = ProfileRestoreSource(read: { request in
            guard case let .settings(index) = request else { return nil }
            let language = index == 1 ? "fr" : "de"
            return Data(#"[{"settings_json":{"features":{"player_settings":{"preferred_audio_language":{"type":"string","value":"\#(language)"}}}}}]"#.utf8)
        }, manifest: { _ in nil })
        return try await ProfileRestore.fetchResources(for: sorted, source: source)
    }

    private func write<T: Encodable>(_ value: T, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(value).write(to: file, options: .atomic)
    }

    @Test func repeatedLaunchAndRestoreKeepBothAccountProfilesBeyondTheLocalLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-launch-\(UUID())")
        let history = root.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("settings.json")
        let locals = (1...6).map { Profile(name: "Local \($0)") }
        let data = Dictionary(uniqueKeysWithValues: locals.map { ($0.id.uuidString, ProfileData()) })
        var local = AppData(profiles: locals, activeProfileID: locals.first?.id, perProfile: data)
        local.perProfile[locals[0].id.uuidString]?.playback.preferredAudioLanguage = "es"
        let rows = try await accountRows()
        var saved = ProfileRestore.merge(rows, locks: [:], owner: owner, backend: backend, into: local).document
        let first = try #require(saved.profiles.first { $0.profileIndex == 1 })
        let second = try #require(saved.profiles.first { $0.profileIndex == 2 })
        let expectedIDs = locals.map(\.id) + [first.id, second.id]
        #expect(Set(expectedIDs).count == 8)
        #expect(saved.activeProfileID == first.id)
        saved.activeProfileID = second.id
        // A user edit to a field absent from the account response must survive.
        // Imported settings can have lower-case UUID keys.
        let selectedData = saved.perProfile.removeValue(forKey: second.id.uuidString)
        var edited = try #require(selectedData)
        edited.playback.alwaysResume = false
        saved.perProfile[second.id.uuidString.lowercased()] = edited

        // Progress and source choices live outside settings.json. The two
        // viewers stopped at different positions in the same movie.
        let movie = MediaItem(id: "fixture-film", type: .movie, name: "Fixture")
        let memory = StreamSourceMemory(directory: root)
        for (profile, position) in [(first, 120.0), (second, 540.0)] {
            let entry = WatchHistoryEntry(id: movie.id, itemID: movie.id, mediaType: "movie",
                                          title: movie.name, positionSeconds: position, durationSeconds: 1800)
            try write([entry], to: history.appendingPathComponent("\(profile.id.uuidString.lowercased()).json"))
            let pick = ScoredStream(stream: .init(name: profile.name), addonName: "Fixture",
                                    addonLogo: nil, addonBase: "https://fixture.invalid/manifest.json")
            await memory.remember(pick, item: movie, video: nil, profileID: profile.id)
        }

        for _ in 0..<2 {
            try write(saved, to: file)
            let decoded = try #require(Settings.readDocument(at: file))
            let launch = Settings.startupDocument(decoded)
            #expect(launch.appearance.appearanceProfileID == second.id)
            let restored = ProfileRestore.merge(rows, locks: [:], owner: owner, backend: backend, into: launch)
            #expect(restored.summary.playbackCount == 2)
            for document in [launch, restored.document] {
                #expect(document.profiles.map(\.id) == expectedIDs)
                #expect(document.profiles.compactMap(\.profileIndex) == [1, 2])
                #expect(document.activeProfileID == second.id)
                #expect(Set(document.perProfile.keys) == Set(expectedIDs.map(\.uuidString)))
                #expect(document.perProfile[locals[0].id.uuidString]?.playback.preferredAudioLanguage == "es")
                #expect(document.perProfile[first.id.uuidString]?.playback.preferredAudioLanguage == "fr")
                #expect(document.perProfile[second.id.uuidString]?.playback.preferredAudioLanguage == "de")
                #expect(document.perProfile[second.id.uuidString]?.playback.alwaysResume == false)
                let active = try #require(document.activeProfileID)
                let name = Settings.historyFile(profileKey: active.uuidString).lastPathComponent
                let entries = try #require(Settings.readHistory(at: history.appendingPathComponent(name)))
                #expect(entries.map(\.positionSeconds) == [540])
                let reloaded = StreamSourceMemory(directory: root)
                let choice = await reloaded.selectedSource(itemID: movie.id, mediaType: "movie", profileID: active)
                #expect(choice?.stream.name == second.name)
            }
            saved = restored.document
        }
    }

    @Test func startupRespectsRememberPreferenceAndRepairsMissingSelections() throws {
        let first = Profile(name: "First"), second = Profile(name: "Second")
        var saved = AppData(profiles: [first, second], activeProfileID: second.id)
        saved.appearance.rememberLastProfile = false
        #expect(saved.restoredProfileID == second.id)
        let forgotten = Settings.startupDocument(saved)
        #expect(forgotten.activeProfileID == first.id)
        #expect(forgotten.appearance.appearanceProfileID == first.id)
        #expect(!AppGateView.mayEnter(profile: first, confirmedID: nil, profileCount: forgotten.profiles.count,
                                      rememberLast: forgotten.appearance.rememberLastProfile))
        saved.appearance.rememberLastProfile = true
        let dangling = UUID()
        saved.perProfile[dangling.uuidString] = ProfileData()
        for missing in [nil, dangling] as [UUID?] {
            saved.activeProfileID = missing
            #expect(saved.restoredProfileID == first.id)
            #expect(Settings.startupDocument(saved).activeProfileID == first.id)
        }
        let empty = AppData()
        #expect(empty.restoredProfileID == nil)
        let launch = Settings.startupDocument(empty)
        let initial = try #require(launch.profiles.first)
        #expect(launch.profiles.count == 1)
        #expect(initial.name == "You")
        #expect(launch.activeProfileID == initial.id)
        #expect(launch.perProfile[initial.id.uuidString] != nil)
    }

    @Test func matchingIndicesCannotRebindProfilesFromAnotherOwnerOrBackend() async throws {
        var otherOwner = Profile(name: "First", profileIndex: 1)
        otherOwner.remoteOwnerID = "other-fixture-owner"
        otherOwner.remoteOwnerBackend = backend
        var otherBackend = Profile(name: "Second", profileIndex: 2)
        otherBackend.remoteOwnerID = owner
        otherBackend.remoteOwnerBackend = "other-fixture-backend"
        let foreign = [otherOwner, otherBackend]
        let saved = AppData(profiles: foreign, activeProfileID: otherBackend.id)
        let rows = try await accountRows()
        let result = ProfileRestore.merge(rows, locks: [:], owner: owner, backend: backend,
                                          into: Settings.startupDocument(saved)).document
        #expect(Array(result.profiles.prefix(2)) == foreign)
        let linked = result.profiles.filter { $0.remoteOwnerID == owner && $0.remoteOwnerBackend == backend }
        #expect(linked.compactMap(\.profileIndex) == [1, 2])
        #expect(Set(linked.map(\.id)).isDisjoint(with: foreign.map(\.id)))
        #expect(result.activeProfileID == linked.first?.id)
    }

    @Test func retainingRestoredRowsDoesNotIncreaseTheCreationLimit() {
        #expect(Profile.maxProfiles == 6)
        let profiles = (1...8).map { Profile(name: "Fixture \($0)") }
        #expect(ProfilePickerState.items(Array(profiles.prefix(5))).contains(.add))
        for count in [6, 8] {
            let rows = Array(profiles.prefix(count))
            let expected = rows.map { ProfilePickerState.Item.profile($0.id) }
            #expect(ProfilePickerState.items(rows) == expected)
            var picker = ProfilePickerState()
            let action = picker.choose(.add, in: rows)
            #expect(action == nil)
        }
    }
}
