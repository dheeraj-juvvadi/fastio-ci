import FastioRecsBridge
import SwiftUI
import AppKit

// MARK: - Search field
//
// Port of `NuvioInputField` usage in `SearchScreen`: surface-card container,
// focus ring in the palette's `borderFocus`, magnifier glyph and a trailing
// clear button while a query is present.

struct SearchFieldView: View {
    @Binding var query: String
    @FocusState.Binding var isFocused: Bool
    var onSubmit: () -> Void = {}
    /// Return true only when a keyboard target was moved/consumed; otherwise
    /// the text field keeps its normal caret behaviour.
    var onMoveUp: (() -> Bool)? = nil
    var onMoveDown: (() -> Bool)? = nil
    var selectAllGeneration: Int = 0
    var onDetails: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(isFocused ? Theme.ink2 : Theme.ink3)

            TextField(DiscoverText.placeholder, text: $query)
                .textFieldStyle(.plain)
                .jbs(17, .regular)
                .foregroundStyle(Theme.ink)
                .tint(Theme.lamp)
                .accessibilityLabel("Search movies and series")
                .focused($isFocused)
                .onSubmit(onSubmit)
                .onKeyPress(keys: [.return], phases: [.down]) { press in
                    guard press.modifiers.contains(.command), let onDetails else { return .ignored }
                    onDetails()
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    onMoveUp?() == true ? .handled : .ignored
                }
                .onKeyPress(.downArrow) {
                    onMoveDown?() == true ? .handled : .ignored
                }

            if !query.isEmpty {
                Droplet(icon: "xmark", size: 32, accessibilityTitle: DiscoverText.clearSearch) {
                    query = ""
                }
                .help(DiscoverText.clearSearch)
                .transition(reduceMotion ? .opacity : .scale(scale: 0.8).combined(with: .opacity))
            }
            FTag("⌘K")
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 18)
        .frame(height: 52)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card)
            .strokeBorder(isFocused ? Theme.ink2 : Theme.fill2, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { isFocused = true }
        .fMotion(.easeOut(duration: 0.12), value: isFocused)
        .fMotion(Motion.tap, value: query.isEmpty)
        .task(id: selectAllGeneration) {
            DispatchQueue.main.async {
                guard isFocused, let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                      editor.isFieldEditor else { return }
                editor.selectAll(nil)
            }
        }
    }
}

// MARK: - Recent searches
//
// Port of `SearchRecentSection` / `SearchRecentRow`: a bordered list of the
// persisted queries, each tappable to re-run and with a trailing remove.

struct SearchRecentSearchesView: View {
    @ObservedObject private var history = SearchHistoryStore.shared
    let recents: [String]
    var highlightedQuery: String? = nil
    var onSelect: (String) -> Void
    var onRemove: (String) -> Void
    var horizontalPadding: CGFloat = 24
    var scrollMemory: BrowseHorizontalScrollMemory? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                SearchSectionLabel("Recent searches")
                Spacer()
                if !recents.isEmpty {
                    PillButton(title: "Clear all", height: 32) { history.clear() }
                }
                if history.canUndoClear {
                    PillButton(title: "Undo clear", height: 32) { history.undoClear() }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(recents, id: \.self) { query in
                        HStack(spacing: 2) {
                            Button { onSelect(query) } label: {
                                Label(query, systemImage: "clock.arrow.circlepath")
                                    .font(FFont.body)
                                    .lineLimit(1)
                                    .padding(.leading, 14)
                                    .padding(.trailing, 8)
                                    .frame(height: 36)
                            }
                            .buttonStyle(.plain)
                            .help("Search for \(query)")
                            Droplet(icon: "xmark", size: 32,
                                    accessibilityTitle: "Remove recent search \(query)") {
                                onRemove(query)
                            }
                        }
                        .padding(.trailing, 2)
                        .foregroundStyle(query == highlightedQuery ? Theme.canvas : Theme.ink2)
                        .background(query == highlightedQuery ? Theme.ink : .clear, in: Capsule())
                        .fGlass(Capsule(), style: .flat, interactive: true)
                        .fFocusRing(Capsule(), isFocused: query == highlightedQuery)
                    }
                }
                .padding(.vertical, 4)
            }
            .restoreHorizontalBrowseScroll(scrollMemory)
        }
        .padding(.horizontal, horizontalPadding)
    }
}

/// The field sends an event rather than keeping a second selection index.
/// Results resolve each event against the same list the viewer sees.
struct SearchFieldCommand: Equatable {
    enum Action { case moveToList, play, details }
    let action: Action
    let id = UUID()
}

struct SearchScreen: View {
    var onOpenDetails: ((MediaItem) -> Void)?
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var history = SearchHistoryStore.shared
    @ObservedObject private var focusRequest = SearchFocusState.shared
    @StateObject private var store = DiscoverSearchStore()
    @Environment(\.screenIsActive) private var active
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @State private var path = NavigationPath()
    @State private var query: String
    @FocusState private var focused: Bool
    @State private var command: SearchFieldCommand?
    @State private var recentSelection = SearchKeyboardSelection()
    @State private var searchTask: Task<Void, Never>?
    @State private var lastRequested: String?
    @State private var searchProfile: UUID?
    @State private var lastFocusGeneration = 0
    @State private var showingDiscover = false

    init(onOpenDetails: ((MediaItem) -> Void)? = nil, initialQuery: String = "") {
        self.onOpenDetails = onOpenDetails
        _query = State(initialValue: initialQuery)
    }

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hideUpcoming: Bool { desktopScale != nil && settings.home.hideUnreleased }

    private var navigation: some View {
        NavigationStack(path: $path) {
            Group {
                if let scale = desktopScale {
                    NuvioSearchPage(scale: scale, query: $query, focused: $focused, store: store,
                        hideUnreleased: hideUpcoming, highlighted: selectedRecent, onMoveRecent: moveRecent,
                        onRecentSubmit: submit, onOpen: open, onAll: { path.append(store.gridTarget(for: $0)) },
                        onRetry: requestSearch)
                        .id(settings.activeProfileID)
                } else { classicSearch }
            }
            .background(Theme.canvas)
            .artContext(false)
            .navigationDestination(for: DiscoverGridTarget.self) { target in
                DiscoverCatalogGridScreen(target: target, store: store, onOpenDetails: open)
            }
            .navigationDestination(for: MediaItem.self) { DetailScreen(item: $0) }
            .onExitCommand { if !query.isEmpty { clear() } else { focused = false } }
        }
    }

    var body: some View { lifecycle(navigation) }

    private var classicSearch: some View {
            GeometryReader { geometry in
                let inset: CGFloat = geometry.size.width >= 1120 ? 48 : geometry.size.width >= 700 ? 28 : 16
                VStack(alignment: .leading, spacing: 12) {
                    SearchFieldView(query: $query, isFocused: $focused, onSubmit: submit,
                                    onMoveUp: { moveRecent(-1) },
                                    onMoveDown: moveDown,
                                    selectAllGeneration: focusRequest.generation,
                                    onDetails: { send(.details) })
                    SearchResultsView(
                        store: store,
                        onSeeAll: { path.append(store.gridTarget(for: $0)) },
                        onOpenDetails: open, onRetry: requestSearch,
                        horizontalPadding: 0, query: trimmed, fieldCommand: command,
                        onFocusField: { focused = true },
                        onClear: clear,
                        onSelectRecent: { value in query = value; focused = true },
                        onDiscover: { showingDiscover = true },
                        highlightedRecent: selectedRecent
                    )
                    .id(settings.activeProfileID)
                }
                .padding(.horizontal, inset)
                .padding(.top, geometry.size.height >= 680 ? 36 : 24)
            }
    }

    private func lifecycle(_ content: some View) -> some View {
        content
        .environment(\.pushTitle, PushTitleAction { path.append($0) })
        .sheet(isPresented: $showingDiscover) {
            DetailSheetPage {
                VStack(spacing: 0) {
                    DiscoverScreen()
                    PillButton(title: "Done", height: 32) { showingDiscover = false }.padding(.bottom, 12)
                }
                .background(Theme.canvas)
            }
        }
        .onReceive(AppNavigator.shared.$requestedQuery) { requested in
            guard let requested else { return }
            AppNavigator.shared.requestedQuery = nil
            path = NavigationPath()
            query = requested
        }
        .onChange(of: active && !ArtworkVisibility.shared.suspended, initial: true) { _, now in
            if now {
                if store.isPending { requestSearch() }
                else if !trimmed.isEmpty, lastRequested != trimmed { scheduleSearch() }
                else { store.resumeRequests() }
                applyFocusRequest()
            } else {
                focused = false
                searchTask?.cancel()
                store.pauseRequests()
            }
        }
        .onChange(of: focusRequest.generation) { _, _ in applyFocusRequest() }
        .onChange(of: focused) { _, now in
            if now && active && !SnapshotHarness.isActive { TitleIndexWarmer.shared.warmConnections(settings.addons) }
            if !now { recentSelection.clear() }
        }
        .onChange(of: settings.activeProfileID) { _, _ in
            clear()
            path = NavigationPath()
            showingDiscover = false
            store.selectedAddon = nil
            store.clear()
            lastRequested = nil
        }
        .onChange(of: settings.addons) { _, _ in scheduleSearch() }
        .onChange(of: hideUpcoming) { _, _ in scheduleSearch() }
        .onChange(of: query) { _, _ in recentSelection.clear(); scheduleSearch() }
        .onDisappear { searchTask?.cancel(); store.clear(); lastRequested = nil }
        .onChange(of: store.isLoading) { _, now in
            guard !now, active, !SnapshotHarness.isActive, searchProfile == settings.activeProfileID,
                  let value = lastRequested, value == trimmed, !store.sections.isEmpty else { return }
            history.record(value)
        }
    }

    private var selectedRecent: String? {
        guard trimmed.isEmpty, focused,
              let index = recentSelection.resolvedIndex(count: history.visible.count) else { return nil }
        return history.visible[index]
    }

    private func moveRecent(_ step: Int) -> Bool {
        guard trimmed.isEmpty, !history.visible.isEmpty else { return false }
        recentSelection.move(by: step, count: history.visible.count)
        return true
    }

    private func moveDown() -> Bool {
        if recentSelection.hasSelection || WatchHistory.shared.entries.isEmpty {
            if moveRecent(1) { return true }
        }
        send(.moveToList)
        return true
    }

    private func send(_ action: SearchFieldCommand.Action) {
        guard active else { return }
        command = SearchFieldCommand(action: action)
    }

    private func applyFocusRequest() {
        guard active, lastFocusGeneration != focusRequest.generation else { return }
        lastFocusGeneration = focusRequest.generation
        if !path.isEmpty { path = NavigationPath() }
        focused = true
    }

    private func clear() {
        query = ""
        focused = active
    }

    private func open(_ item: MediaItem) {
        if history.enabled, !SnapshotHarness.isActive, let media = RecsMedia(item: item) {
            ForYouHost.shared.record(.search, media: media)
        }
        if let onOpenDetails { onOpenDetails(item) } else { path.append(item) }
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        lastRequested = nil
        guard active, !ArtworkVisibility.shared.suspended, trimmed.count >= (desktopScale == nil ? 2 : 1)
        else { store.clear(); return }
        store.preview(query: trimmed, addons: settings.addons, hideUnreleased: hideUpcoming)
        searchTask = Task {
            try? await Task.sleep(for: DiscoverSearchStore.typingPause)
            guard !Task.isCancelled, active else { return }
            requestSearch()
        }
    }

    private func requestSearch() {
        guard active, !ArtworkVisibility.shared.suspended, !trimmed.isEmpty else { return }
        lastRequested = trimmed
        searchProfile = settings.activeProfileID
        store.search(query: trimmed, addons: settings.addons, hideUnreleased: hideUpcoming)
    }

    private func submit() {
        if let selectedRecent { query = selectedRecent; return }
        guard !trimmed.isEmpty else { return }
        if !SnapshotHarness.isActive { history.record(trimmed) }
        if !store.displayItems.isEmpty || (lastRequested == trimmed && !store.isLoading) { send(.play) }
        else { searchTask?.cancel(); requestSearch() }
    }
}
