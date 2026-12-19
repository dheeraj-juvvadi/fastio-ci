import Combine
import SwiftUI
import Testing
@testable import Fastio

@MainActor
struct SettingsLedgerTests {
    @Test func detectsChangesAndUndoRestoresThePreviousValue() {
        var value = 90
        let binding = Binding(get: { value }, set: { value = $0 })
        let field = SettingsLedgerField(
            chapter: .buffer, title: "Cache seconds", binding: binding,
            defaultValue: PlaybackSettings().cacheSeconds, format: { "\($0) s" }
        )
        let history = SettingsLedgerHistory()
        #expect(!field.isChanged())
        value = 180
        #expect(field.isChanged())
        history.reset([field], label: "Cache seconds reset")
        #expect(value == 90)
        #expect(!field.isChanged())
        history.undo()
        #expect(value == 180)
        #expect(field.isChanged())
    }

    @Test func groupedUndoPreservesIndependentEditsAndSkipsStaleValues() {
        var cache = 180
        var connections = 20
        let cacheBinding = Binding(get: { cache }, set: { cache = $0 })
        let connectionsBinding = Binding(get: { connections }, set: { connections = $0 })
        let history = SettingsLedgerHistory()
        history.record("Buffer reset", edits: [
            SettingsLedgerEdit.apply(90, to: cacheBinding),
            SettingsLedgerEdit.apply(12, to: connectionsBinding)
        ].compactMap { $0 })
        #expect(cache == 90)
        #expect(connections == 12)
        cache = 120
        history.undo()
        #expect(cache == 120)
        #expect(connections == 20)
    }

    @Test func noOpDoesNotCreateAnUndoEntryAndClearDropsHistory() {
        var value = false
        let binding = Binding(get: { value }, set: { value = $0 })
        let history = SettingsLedgerHistory()
        #expect(SettingsLedgerEdit.apply(false, to: binding) == nil)
        history.record("Edit", edits: [SettingsLedgerEdit.apply(true, to: binding)].compactMap { $0 })
        #expect(history.lastAction == "Edit")
        history.clear()
        history.undo()
        #expect(history.lastAction == nil)
        #expect(value)
    }

    @Test func sliderRecordsOneDragAndEachKeyboardStep() {
        var value = 90.0
        let binding = Binding(get: { value }, set: { value = $0 })
        let history = SettingsLedgerHistory()
        let slider = SettingsLedgerSliderEdit()

        slider.editingChanged(true, binding: binding, title: "Cache seconds", history: history)
        for next in [100.0, 120.0, 180.0] {
            slider.set(next, in: binding, title: "Cache seconds", history: history)
        }
        #expect(value == 180)
        #expect(history.lastAction == nil)
        slider.editingChanged(false, binding: binding, title: "Cache seconds", history: history)
        #expect(history.revision == 1)
        history.undo()
        #expect(history.lastAction == nil)
        #expect(value == 90)

        slider.set(100, in: binding, title: "Cache seconds", history: history)
        slider.set(110, in: binding, title: "Cache seconds", history: history)
        history.undo()
        #expect(value == 100)
        history.undo()
        #expect(value == 90)

        slider.editingChanged(true, binding: binding, title: "Cache seconds", history: history)
        slider.set(180, in: binding, title: "Cache seconds", history: history)
        slider.set(90, in: binding, title: "Cache seconds", history: history)
        slider.editingChanged(false, binding: binding, title: "Cache seconds", history: history)
        #expect(history.lastAction == nil)
    }

    @Test func profileSwitchClearsUndoAndRejectsLateDragWrites() {
        let first = UUID()
        let second = UUID()
        let profiles = TestProfileSelection(first)
        var values = [first: 90.0, second: 120.0]
        let binding = Binding(get: { values[profiles.active!]! }, set: { values[profiles.active!] = $0 })
        let history = SettingsLedgerHistory(activeProfile: profiles.$active)
        let slider = SettingsLedgerSliderEdit()

        slider.set(100, in: binding, title: "Cache seconds", history: history)
        profiles.active = first
        #expect(history.lastAction == "Cache seconds")
        slider.editingChanged(true, binding: binding, title: "Cache seconds", history: history)
        slider.set(110, in: binding, title: "Cache seconds", history: history)
        profiles.active = second
        slider.set(180, in: binding, title: "Cache seconds", history: history)
        slider.editingChanged(false, binding: binding, title: "Cache seconds", history: history)
        history.undo()
        #expect(history.lastAction == nil)
        #expect(binding.wrappedValue == 120)

        profiles.active = first
        #expect(binding.wrappedValue == 110)
        #expect(history.lastAction == nil)
    }

    @Test func searchShortcutsStayInSettingsAndOtherwiseOpenContentSearch() {
        for tab in AppTab.allCases {
            #expect(tab.searchShortcutDestination == (tab == .settings ? .settings : .search))
        }
        let titlePage = SettingsSearchIndex.results(for: "Title page").first { $0.id == "detail-page" }
        #expect(titlePage?.route == .meta)
    }

    private final class TestProfileSelection {
        @Published var active: UUID?

        init(_ active: UUID) {
            self.active = active
        }
    }

    @Test func oldRoutesResolveToVisibleChapters() {
        let routes: [SettingsRoute] = [.root, .playback, .downloads, .sources, .debrid, .addons, .streams,
            .mediaServers, .plugins, .skipSources, .subtitles, .appearance, .home, .continueWatching,
            .posters, .meta, .profiles, .integrations, .tracking, .notifications, .privacy,
            .contentDiscovery, .backup, .advanced, .about, .licenses]
        for route in routes {
            let (area, chapter) = SettingsArea.destination(for: route)
            if route == .root {
                #expect(area == .overview)
                #expect(chapter == nil)
            } else {
                #expect(chapter.map { area.chapters.contains($0) } == true)
            }
        }
    }
}
