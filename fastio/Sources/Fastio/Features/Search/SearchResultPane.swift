import SwiftUI

/// Owned above the retiring pane. Only the pane observes keyboard movement.
/// Keep a single inspector offset, not a history of every result inspected.
@MainActor
final class SearchPaneMemory: ObservableObject {
    @Published var selectionID: String?
    let list = BrowseScrollMemory()
    let filters = BrowseHorizontalScrollMemory()
    let people = BrowseHorizontalScrollMemory()
    let legend = BrowseHorizontalScrollMemory()
    let recents = BrowseHorizontalScrollMemory()
    private var inspectorID: String?
    private var inspectorOffset = BrowseScrollMemory()

    func inspector(for id: String) -> BrowseScrollMemory {
        if inspectorID != id {
            inspectorID = id
            // Late geometry callbacks still reference the outgoing inspector.
            inspectorOffset = BrowseScrollMemory()
        }
        return inspectorOffset
    }

    func resetSelection() {
        if selectionID != nil { selectionID = nil }
        list.reset()
        inspectorID = nil
    }
}

struct SearchResultPane<Trailing: View>: View {
    let projection: SearchProjection
    let query: String
    let order: [SearchScope]
    @Binding var scope: SearchScope
    @ObservedObject var memory: SearchPaneMemory
    let fieldCommand: SearchFieldCommand?
    let focusGeneration: Int
    let highlightedID: String?
    let onFocusField: (() -> Void)?
    let onClear: (() -> Void)?
    let onRetry: (() -> Void)?
    let onOpen: (MediaItem) -> Void
    let onPlay: (MediaItem) -> Void
    let onPerson: (SearchPerson) -> Void
    let state: (MediaItem) -> SearchTitleState
    @ViewBuilder var trailing: () -> Trailing

    @Environment(\.screenIsActive) private var active
    @Environment(\.artworkIsVisible) private var selectedTab
    @FocusState private var focused: Bool
    private var selectionID: String? {
        get { memory.selectionID }
        nonmutating set { memory.selectionID = newValue }
    }
    private var selected: SearchHit? { projection.selection(selectionID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { geometry in
                let compact = geometry.size.width < 660
                HStack(alignment: .top, spacing: geometry.size.width > 920 ? 32 : 16) {
                    results(compact: compact)
                    if !compact, let selected {
                        ScrollView { inspector(selected).padding(.bottom, 24) }
                            .restoreBrowseScroll(memory.inspector(for: selected.id))
                            .frame(width: min(440, max(280, geometry.size.width * 0.346)))
                            .scrollIndicators(.hidden)
                            .id(selected.id)
                    }
                }
            }
            if let selected { legend(person: selected.person != nil) }
        }
        // Focus only controls input. Losing it must not replace the art
        // in a selected window, including during a macOS Space transition.
        .environment(\.artworkPhase, ArtworkVisibility.shared.phase.forPane(selected: selectedTab, active: active))
        .onChange(of: active) { _, now in if !now { focused = false } }
        .onChange(of: highlightedID) { _, value in
            if let value, let hit = projection.hits.first(where: {
                $0.person == nil && "\($0.item.type.rawValue)/\($0.item.id)" == value
            }) { selectionID = hit.id }
        }
    }

    private func results(compact: Bool) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 1).id("search-start")
                    if compact, let selected { inspector(selected).padding(.bottom, 20) }
                    if let message = projection.fallbackMessage {
                        Text(message).jbs(14, .regular).foregroundStyle(Theme.ink2).padding(12)
                    }
                    if let top = projection.topHit {
                        heading("Top hit")
                        row(top).id(top.id)
                    }
                    if !projection.people.isEmpty {
                        heading("People").padding(.top, projection.topHit == nil ? 0 : 14)
                        if scope == .people {
                            ForEach(projection.people) { hit in
                                credit(hit, expanded: true)
                            }
                        } else {
                            people.id("search-people")
                        }
                    }
                    if !projection.titles.isEmpty {
                        if projection.fallbackMessage == nil {
                            heading(query.isEmpty ? "Recent" : "Titles")
                                .padding(.top, projection.topHit != nil || !projection.people.isEmpty ? 14 : 0)
                        }
                        ForEach(projection.titles) { hit in row(hit) }
                    }
                    trailing()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 24)
            }
            .restoreBrowseScroll(memory.list)
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onMoveCommand { direction in
                guard active, focused else { return }
                switch direction {
                case .up: move(by: -1, reader: reader)
                case .down: move(by: 1, reader: reader)
                case .left, .right:
                    if selected?.person != nil { move(by: direction == .left ? -1 : 1, reader: reader) }
                default: break
                }
            }
            .onKeyPress(keys: [.return, .space, .tab, .escape], phases: [.down]) { key in
                guard active, focused else { return .ignored }
                switch key.key {
                case .tab:
                    scope = SearchListModel.nextScope(scope, in: order, forward: !key.modifiers.contains(.shift))
                case .escape:
                    guard let onClear else { return .ignored }
                    onClear()
                default:
                    guard let selected else { return .ignored }
                    activate(selected, details: key.modifiers.contains(.command))
                }
                return .handled
            }
            .onChange(of: focusGeneration) { _, _ in beginNavigation(reader) }
            .onChange(of: fieldCommand) { _, command in
                guard active, let command else { return }
                switch command.action {
                case .moveToList: beginNavigation(reader)
                case .details, .play:
                    if let selected { activate(selected, details: command.action == .details) }
                    else if command.action == .play { onRetry?() }
                }
            }
            .onChange(of: scope) { _, _ in reader.scrollTo("search-start", anchor: .top) }
            .onChange(of: query) { _, _ in reader.scrollTo("search-start", anchor: .top) }
        }
    }

    private func beginNavigation(_ reader: ScrollViewProxy) {
        guard active, let first = projection.hits.first else { return }
        focused = true
        selectionID = first.id
        reader.scrollTo("search-start", anchor: .top)
    }

    private func move(by delta: Int, reader: ScrollViewProxy) {
        let hits = projection.hits
        let currentID = selected?.id
        let position = hits.firstIndex { $0.id == currentID }
        guard let next = SearchListModel.step(from: position, by: delta, count: hits.count) else {
            focused = false
            if let onFocusField { onFocusField() } else { SearchFocusState.shared.request() }
            return
        }
        let hit = hits[next]
        selectionID = hit.id
        reader.scrollTo(hit.person == nil || scope == .people ? hit.id : "search-people")
    }

    private func activate(_ hit: SearchHit, details: Bool) {
        if let person = hit.person, person.tmdbID != nil { onPerson(person) }
        else if details || hit.person != nil { onOpen(hit.item) }
        else { onPlay(hit.item) }
    }

    private func inspector(_ hit: SearchHit) -> some View {
        SearchInspector(state: state(hit.item), person: hit.person,
                        play: { onPlay(hit.item) }, open: { onOpen(hit.item) },
                        openPerson: { activate(hit, details: true) })
    }

    private func heading(_ value: String) -> some View {
        SearchSectionLabel(value).padding(.leading, 12).padding(.bottom, 8)
    }

    private func row(_ hit: SearchHit) -> some View {
        SearchResultRow(state: state(hit.item), selected: selected?.id == hit.id, focused: focused,
                        select: { selectionID = hit.id; focused = true },
                        open: { onOpen(hit.item) }, play: { onPlay(hit.item) })
    }

    @ViewBuilder private func credit(_ hit: SearchHit, expanded: Bool) -> some View {
        if let person = hit.person {
            SearchPersonRow(person: person, selected: selected?.id == hit.id,
                            creditTitle: expanded ? hit.item.name : nil) {
                selectionID = hit.id
                focused = true
            }
            .accessibilityAction(named: "Details") { activate(hit, details: true) }
        }
    }

    private var people: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 2) {
                    ForEach(projection.people) { hit in
                        credit(hit, expanded: false)
                    }
                }
            }
            .restoreHorizontalBrowseScroll(memory.people)
            .frame(height: 50)
            .onChange(of: selected?.person?.id) { _, key in if let key { reader.scrollTo(key) } }
        }
    }

    private func legend(person: Bool) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 22) {
                key("↑↓", "Move")
                key("↵", person ? "Open" : "Play")
                if !person { key("⌘↵", "Details") }
                key("⇥", "Filter")
                if !query.isEmpty { key("esc", "Clear") }
            }
            .padding(.vertical, 11)
        }
        .restoreHorizontalBrowseScroll(memory.legend)
        .overlay(alignment: .top) { Rectangle().fill(Theme.fill2).frame(height: 1) }
        .foregroundStyle(Theme.ink2)
    }

    private func key(_ symbol: String, _ action: String) -> some View {
        HStack(spacing: 6) {
            Text(symbol).font(.system(size: 11, weight: .medium, design: .monospaced))
                .padding(.horizontal, 6).frame(height: 21)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.fill2))
            Text(action).jbs(12, .regular)
        }
    }
}
