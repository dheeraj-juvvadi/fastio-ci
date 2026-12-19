import SwiftUI

extension LibraryScreen {
    var providerListCandidates: [LibraryItem] {
        var seen = Set<String>()
        return (sourceItems + store.savedItems).filter { seen.insert($0.displayKey).inserted }
    }

    var sourceConnected: Bool {
        if source.isMediaServer { return servers.isConnected(source) }
        guard let provider = source.provider else { return source == .local }
        let state = credentials.state(for: provider, profileID: settings.activeProfileID?.uuidString)
        return state.isAuthenticated || (provider == .mdblist && state.hasAPIKey)
    }

    var sourceIdentity: String {
        if source.isMediaServer { return "\(settings.activeProfileID?.uuidString ?? "guest"):\(source.rawValue):\(servers.revision)" }
        let state = source.provider.map { credentials.state(for: $0, profileID: settings.activeProfileID?.uuidString) }
        return RemoteLibraryStore.identity(source: source, profileID: settings.activeProfileID, state: state)
    }

    var sourceItems: [LibraryItem] {
        source == .local ? store.savedItems : remote.identity == sourceIdentity ? remote.snapshot?.items ?? [] : []
    }

    var sourceLists: [RemoteLibraryList] {
        source == .local ? collections.ordered.map {
            RemoteLibraryList(id: $0.id, title: $0.title, description: $0.description, privacy: "Private · on this Mac")
        } : remote.identity == sourceIdentity ? remote.snapshot?.lists ?? [] : []
    }

    var filteredItems: [LibraryItem] {
        sourceItems.filter { item in
            let isWatched = watchedOverrides[item.displayKey] ??
                (watched.isPosterWatched(id: item.id, type: item.type)
                 || (source != .local && remote.snapshot?.watchedKeys.contains(item.displayKey) == true))
            return (selectedType == nil || item.type == selectedType) && filters.includes(item, isWatched: isWatched)
        }
    }

    var sourceSections: [LibrarySection] {
        Dictionary(grouping: filteredItems, by: \.type).map { type, items in
            LibrarySection(type: type, displayTitle: libraryDisplayTitle(type), items: items)
        }.sorted { $0.displayTitle < $1.displayTitle }
    }

    var sourceControls: some View {
        LibraryFilterChip(title: "Library source and lists", label: source.rawValue) {
            ForEach(LibrarySource.allCases) { candidate in
                Button { source = candidate } label: {
                    if source == candidate { Label(candidate.rawValue, systemImage: "checkmark") }
                    else { Text(candidate.rawValue) }
                }
            }
            if sourceConnected {
                Menu("Lists") {
                    Button("All lists") { filters.listID = nil }
                    ForEach(sourceLists) { list in
                        Button { filters.listID = list.id } label: {
                            if filters.listID == list.id { Label(list.title, systemImage: "checkmark") }
                            else { Text(list.title) }
                        }
                    }
                }
                if source == .mdblist { Button("Manage lists…", systemImage: "list.bullet.rectangle") { showingProviderLists = true } }
                Button("Search and filters…", systemImage: "line.3.horizontal.decrease") { showingSourceFilters = true }
            }
            Button("Refresh", systemImage: "arrow.clockwise", action: refreshSource)
                .disabled(remote.loading || !sourceConnected || !servers.busy.isEmpty)
            if source.provider != nil {
                Button("Connect / manage tracking…", systemImage: "person.crop.circle") { showingTracking = true }
            }
            if source.isMediaServer {
                Button("Connect / manage servers…", systemImage: "externaldrive") { showingServers = true }
            }
            if source == .local {
                Menu("Library views") {
                    ForEach(LibraryTab.allCases) { tab in
                        Button(tab.title) { showLibraryTab(tab) }
                    }
                }
                Button("New collection…", systemImage: "folder.badge.plus", action: presentNewCollection)
                Button("Import / export collections…") { showingCollectionTransfer = true }
            }
            Menu("Layout") {
                Button("Poster grid") { showLibraryLayout(.vertical) }
                Button("Horizontal shelves") { showLibraryLayout(.horizontal) }
            }
        }
    }

    var sourceFilterPopover: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitle("Find in library.")
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.ink3)
                TextField("Search in library", text: $filters.query)
                    .textFieldStyle(.plain)
                    .font(FFont.body)
                    .foregroundStyle(Theme.ink)
                    .accessibilityLabel("Search in library")
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .fGlass(Capsule(), interactive: true)
            HStack(spacing: 8) {
                LibraryFilterChip(title: "Type", label: selectedType.map(libraryDisplayTitle) ?? "All types") {
                    Button("All types") { selectedType = nil }
                    ForEach(Array(Set(sourceItems.map(\.type))).sorted(), id: \.self) { type in
                        Button(libraryDisplayTitle(type)) { selectedType = type }
                    }
                }
                LibraryFilterChip(title: "Genre", label: filters.genre ?? "All genres") {
                    Button("All genres") { filters.genre = nil }
                    ForEach(Array(Set(sourceItems.flatMap(\.genres))).sorted(), id: \.self) { genre in
                        Button(genre) { filters.genre = genre }
                    }
                }
            }
            HStack(spacing: 8) {
                LibraryFilterChip(title: "Year", label: filters.year ?? "All years") {
                    Button("All years") { filters.year = nil }
                    ForEach(Array(Set(sourceItems.compactMap { $0.mediaItem.year.map(String.init) })).sorted().reversed(), id: \.self) { year in
                        Button(year) { filters.year = year }
                    }
                }
                LibraryFilterChip(title: "Watch state", label: filters.watched.map { $0 ? "Watched" : "Unwatched" } ?? "Any watch state") {
                    Button("Any watch state") { filters.watched = nil }
                    Button("Watched") { filters.watched = true }
                    Button("Unwatched") { filters.watched = false }
                }
            }
            if let list = sourceLists.first(where: { $0.id == filters.listID }) {
                Text([list.description, list.privacy].compactMap { $0 }.joined(separator: " · "))
                    .font(FFont.caption).foregroundStyle(Theme.ink2)
            }
            HStack {
                PillButton(title: "Reset (\(filters.count + (selectedType == nil ? 0 : 1)))", height: 32) {
                    filters = LibraryFilters()
                    selectedType = nil
                }
                Spacer()
                PillButton(title: "Done", height: 32) { showingSourceFilters = false }
            }
        }
        .padding(24)
        .frame(width: 400)
        .background(Theme.canvas)
    }

    func refreshSource() {
        if source.isMediaServer {
            Task {
                for connection in servers.connections where connection.provider.librarySource == source {
                    await servers.sync(connection.id)
                }
            }
        } else { refreshID = UUID() }
    }

    @ViewBuilder var remoteContent: some View {
        if !sourceConnected {
            VStack(spacing: 16) {
                SectionTitle("Connect \(source.rawValue).")
                Text(source.isMediaServer ? "Choose your server libraries in Media Servers." :
                     "Connect this profile in Tracking to browse account lists.")
                    .font(FFont.body).foregroundStyle(Theme.ink2)
                PillButton(title: source.isMediaServer ? "Open Media Servers" : "Open Tracking", icon: "plus") {
                    if source.isMediaServer { showingServers = true } else { showingTracking = true }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 320)
            .padding(.horizontal, horizontalPadding)
        } else {
            if remote.loading {
                libraryLoadingGrid
            } else if remote.error != nil {
                VStack(spacing: 16) {
                    SectionTitle("Couldn’t refresh \(source.rawValue).")
                    PillButton(title: "Retry", icon: "arrow.clockwise", action: refreshSource)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
                if !sourceItems.isEmpty { savedContent }
            } else {
                if let expandedSection { sectionGrid(expandedSection) } else { savedContent }
            }
            if let date = remote.snapshot?.fetchedAt, date != .distantPast {
                Text("Last fetched \(date.formatted()) · Use Manage lists for MDBList static list changes; poster actions update this profile.")
                    .font(FFont.caption).foregroundStyle(Theme.ink3)
                    .padding(.horizontal, horizontalPadding)
            } else if source.isMediaServer {
                Text("Select libraries in Media Servers, then Refresh to sync.")
                    .font(FFont.caption).foregroundStyle(Theme.ink2)
                    .padding(.horizontal, horizontalPadding)
            }
        }
    }
}
