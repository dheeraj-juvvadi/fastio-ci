import SwiftUI
import AVFoundation
import Combine
import UniformTypeIdentifiers

struct CollectionDefinitionEditor: View {
    @State var draft: UserCollection
    let storageFile: URL
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionTitle("Edit collection.")
            Form {
                TextField("Name", text: $draft.title)
                Picker("Folder layout", selection: $draft.viewMode) {
                    Text("Tabbed grid").tag("TABBED_GRID")
                    Text("Rows").tag("ROWS")
                    Text("Follow Library layout").tag("FOLLOW_LAYOUT")
                }
                Toggle("Show all sources tab", isOn: $draft.showAllTab)
                Toggle("Pin to top", isOn: $draft.pinToTop)
                ForEach(draft.folders.indices, id: \.self) { index in
                    Section {
                        TextField("Folder name", text: $draft.folders[index].title)
                        DisclosureGroup("Folder appearance") {
                            TextField("Cover image URL", text: $draft.folders[index].coverImageURL)
                            TextField("Focus GIF URL", text: $draft.folders[index].focusGIFURL)
                            Toggle("Animate focused artwork", isOn: $draft.folders[index].focusGIFEnabled)
                            TextField("Folder backdrop URL", text: $draft.folders[index].backdropURL)
                            TextField("Folder video URL", text: $draft.folders[index].videoURL)
                            TextField("Folder title logo URL", text: $draft.folders[index].logoURL)
                            TextField("Cover emoji", text: $draft.folders[index].coverEmoji)
                            Picker("Tile shape", selection: $draft.folders[index].tileShape) {
                                Text("Poster").tag("poster"); Text("Landscape").tag("landscape"); Text("Square").tag("square")
                            }
                            Toggle("Hide folder title", isOn: $draft.folders[index].hideTitle)
                        }
                        ForEach(draft.folders[index].sources.indices, id: \.self) { sourceIndex in
                            CollectionSourceEditor(source: sourceBinding(index, sourceIndex))
                            HStack {
                                Button("Move source up") { var sources = draft.folders[index].sources; sources.swapAt(sourceIndex, sourceIndex - 1); draft.folders[index].sources = sources }.disabled(sourceIndex == 0)
                                Button("Remove source", role: .destructive) { draft.folders[index].sources.remove(at: sourceIndex) }
                            }
                        }
                        Button("Add source", systemImage: "plus") { draft.folders[index].sources.append(CollectionSourceDefinition()) }
                        HStack {
                            Button("Move folder up") { draft.folders.swapAt(index, index - 1) }.disabled(index == 0)
                            Button("Remove folder", role: .destructive) { draft.folders.remove(at: index) }
                        }
                    } header: { Text(draft.folders[index].title) }
                }
                Button("Add folder", systemImage: "folder.badge.plus") { draft.folders.append(CollectionFolderDefinition()) }
            }.formStyle(.grouped)
            if let error { Text(error).foregroundStyle(Theme.ink2) }
            HStack {
                Spacer()
                PillButton(title: "Cancel", height: 32) { dismiss() }
                PillButton(title: "Save", height: 32, isOn: true) {
                    do { try CollectionStore.shared.updateDefinition(draft, expectedFile: storageFile); dismiss() }
                    catch { self.error = error.localizedDescription }
                }
            }
        }.padding(24).frame(width: 680, height: 700).background(Theme.canvas)
    }
    private func sourceBinding(_ folder: Int, _ source: Int) -> Binding<CollectionSourceDefinition> {
        Binding(get: { draft.folders[folder].sources[source] }, set: { draft.folders[folder].sources[source] = $0 })
    }
}

struct CollectionSourceEditor: View {
    @Binding var source: CollectionSourceDefinition
    @ObservedObject private var addons = AddonStore.shared
    private let filterFields: [(String, String)] = [
        ("withGenres", "Include genre IDs"), ("withoutGenres", "Exclude genre IDs"),
        ("releaseDateGte", "Released after (YYYY-MM-DD)"), ("releaseDateLte", "Released before (YYYY-MM-DD)"),
        ("voteAverageGte", "Minimum rating"), ("voteAverageLte", "Maximum rating"), ("voteCountGte", "Minimum votes"),
        ("withOriginalLanguage", "Original language code"), ("withOriginCountry", "Origin country code"),
        ("withKeywords", "Include keyword IDs"), ("withoutKeywords", "Exclude keyword IDs"),
        ("withCompanies", "Include company IDs"), ("withoutCompanies", "Exclude company IDs"), ("withNetworks", "Network IDs"),
        ("year", "Year"), ("watchRegion", "Watch region"), ("withWatchProviders", "Include watch provider IDs"), ("withoutWatchProviders", "Exclude watch provider IDs")]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Source", selection: field("provider", fallback: "addon")) {
                Text("Addon catalog").tag("addon"); Text("TMDB").tag("tmdb"); Text("Trakt public list").tag("trakt")
            }
            TextField("Source title (optional)", text: field("title"))
            if source.provider == "addon" {
                Menu(source["catalogId"].isEmpty ? "Choose catalog" : source["catalogId"]) {
                    ForEach(addons.addons.filter(\.enabled)) { addon in
                        ForEach((addon.manifest?.catalogs ?? []).filter(\.canDiscover), id: \.self) { catalog in
                            Button("\(addon.name) · \(catalog.name ?? catalog.id) · \(catalog.type)") {
                                source["addonId"] = addon.manifest?.id ?? ""
                                source["catalogId"] = catalog.id; source["type"] = catalog.type
                                source["genre"] = catalog.genreExtra?.isRequired == true ? catalog.genreExtra?.options?.first ?? "" : ""
                            }
                        }
                    }
                }
                TextField("Genre (optional unless catalog requires it)", text: field("genre"))
            } else {
                Picker("Media", selection: field("mediaType", fallback: "movie")) { Text("Movies").tag("movie"); Text("Series").tag("tv") }
                if source.provider == "tmdb" {
                    Picker("TMDB source", selection: field("tmdbSourceType", fallback: "DISCOVER")) {
                        ForEach(["DISCOVER", "LIST", "COLLECTION", "COMPANY", "NETWORK", "PERSON", "DIRECTOR"], id: \.self) { Text($0.capitalized).tag($0) }
                    }.onAppear { if source["tmdbSourceType"].isEmpty { source["tmdbSourceType"] = "DISCOVER" } }
                    if source["tmdbSourceType"] != "DISCOVER" { TextField("TMDB ID", text: number("tmdbId")) }
                    Picker("Sort", selection: field("sortBy", fallback: "original")) {
                        ForEach(["original", "popularity.desc", "vote_average.desc", "vote_count.desc", "primary_release_date.desc", "first_air_date.desc"], id: \.self) { Text($0).tag($0) }
                    }
                    if ["DISCOVER", "COMPANY", "NETWORK"].contains(source["tmdbSourceType"]) {
                        DisclosureGroup("Filters") {
                            ForEach(filterFields, id: \.0) { key, label in
                                TextField(label, text: Binding(get: { source.filters[key]?.text ?? "" }, set: { value in
                                    var filters = source.filters
                                    if ["voteAverageGte", "voteAverageLte", "voteCountGte", "year"].contains(key) { filters[key] = Decimal(string: value).map(CollectionJSON.number) }
                                    else { filters[key] = value.isEmpty ? nil : .string(value) }
                                    source.filters = filters
                                }))
                            }
                            Text("TMDB IDs accept comma-separated alternatives or | where supported by TMDB.").font(.caption)
                        }
                    }
                } else {
                    TextField("Numeric Trakt list ID", text: number("traktListId"))
                    Picker("Sort", selection: field("sortBy", fallback: "rank")) {
                        ForEach(["rank", "added", "title", "released", "runtime", "popularity", "percentage", "votes"], id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    Picker("Direction", selection: field("sortHow", fallback: "asc")) { Text("Ascending").tag("asc"); Text("Descending").tag("desc") }
                }
            }
        }.padding(.vertical, 8)
    }
    private func field(_ key: String, fallback: String = "") -> Binding<String> {
        Binding(get: { source[key].isEmpty ? fallback : source[key] }, set: { value in
            source[key] = value
            if key == "provider" { source["sortBy"] = ""; source["sortHow"] = ""; if value == "tmdb" && source["tmdbSourceType"].isEmpty { source["tmdbSourceType"] = "DISCOVER" } }
        })
    }
    private func number(_ key: String) -> Binding<String> { Binding(get: { source[key] }, set: { source.setNumber(key, $0) }) }
}

@MainActor final class FolderVideoPreview: ObservableObject {
    @Published private(set) var player: AVPlayer?

    func play(_ url: URL) {
        stop()
        let next = AVPlayer(url: url)
        player = next
        next.play()
    }

    func stop() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}

/// The folder owns only the selection, filters and scroll positions. Source
/// views can release their loaded pages whenever they leave the screen.
@MainActor final class CollectionFolderBrowsing: ObservableObject {
    @Published var selected: Int
    @Published private var filters = [Int: String]()
    private var positions = [Int: BrowseScrollMemory]()
    let rows = LibraryHorizontalOffsets()

    init(showAll: Bool) { selected = showAll ? -1 : 0 }

    func query(for source: Int) -> Binding<String> {
        Binding(get: { self.filters[source, default: ""] }, set: { self.filters[source] = $0 })
    }

    func position(rows: Bool) -> BrowseScrollMemory {
        let key = rows ? -2 : selected
        if let position = positions[key] { return position }
        let position = BrowseScrollMemory()
        positions[key] = position
        return position
    }
}

private struct FolderScrollRestoration: ViewModifier {
    let memory: BrowseScrollMemory
    @State private var scroll = ScrollPosition()
    @State private var pending: CGFloat?
    @State private var mounted = false

    private struct Sample: Equatable {
        let y: CGFloat
        let limit: CGFloat
    }

    func body(content: Content) -> some View {
        content
            .scrollPosition($scroll)
            .onAppear {
                mounted = true
                pending = memory.beginRestore()
                if let pending { scroll.scrollTo(y: pending) }
            }
            .onDisappear { mounted = false }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { pending = nil }
            }
            .onScrollGeometryChange(for: Sample?.self) { geometry in
                let viewport = geometry.containerSize.height
                let insets = geometry.contentInsets
                let height = geometry.contentSize.height
                guard viewport > 0, height > 0 else { return nil }
                let y = BrowseRowScrollMemory.offset(geometry.contentOffset.y, top: insets.top,
                                                     bottom: insets.bottom, height: height, viewport: viewport)
                return Sample(y: y, limit: max(0, height + insets.top + insets.bottom - viewport))
            } action: { previous, sample in
                guard mounted, let sample else { return }
                // The first layout often contains just the source picker.
                // Retry as pages arrive, until the user takes over.
                if let pending, abs(sample.y - pending) > 0.5 {
                    if sample.limit != previous?.limit { scroll.scrollTo(y: min(pending, sample.limit)) }
                    return
                }
                pending = nil
                memory.record(sample.y, userInitiated: true)
            }
    }
}

struct CollectionFolderScreen: View {
    let folder: CollectionFolderDefinition
    let viewMode: String
    let showAll: Bool
    @State private var connection: CollectionConnection?
    @StateObject private var preview: FolderVideoPreview

    init(folder: CollectionFolderDefinition, viewMode: String, showAll: Bool, preview: FolderVideoPreview? = nil) {
        self.folder = folder
        self.viewMode = viewMode
        self.showAll = showAll
        _preview = StateObject(wrappedValue: preview ?? FolderVideoPreview())
        _browsing = StateObject(wrappedValue: CollectionFolderBrowsing(showAll: showAll))
    }

    @Environment(\.scenePhase) private var scenePhase
    private var previewURL: URL? {
        guard let url = URL(string: folder.videoURL), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return nil }
        return url
    }
    @StateObject private var browsing: CollectionFolderBrowsing
    @Environment(\.mountsBrowseContent) private var mounted
    @Environment(\.screenIsActive) private var active
    @ObservedObject private var display = LibraryDisplaySettings.shared
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var enrichment = EnrichmentStore.shared
    @ObservedObject private var addons = AddonStore.shared
    @ObservedObject private var credentials = TrackingCredentialStore.shared
    private var usesRows: Bool { viewMode == "ROWS" || (viewMode == "FOLLOW_LAYOUT" && display.layoutMode == .horizontal) }
    var body: some View {
        let memory = browsing.position(rows: usesRows)
        BrowseScrollHost(mounted: mounted) {
            folderContent
                .modifier(FolderScrollRestoration(memory: memory))
                .id(ObjectIdentifier(memory))
        }
        .background(Theme.canvas)
        .onDisappear { preview.stop() }
        .onChange(of: active && mounted) { _, visible in if !visible { preview.stop() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { preview.stop() } }
        .onChange(of: settings.activeProfileID) { _, _ in preview.stop() }
        .onReceive(PlayerBridge.shared.$state.map(\.isActive).removeDuplicates()) { if $0 { preview.stop() } }
        .sheet(item: $connection) { target in
            switch target {
            case .addons: AddonsSettingsScreen(onBack: { connection = nil }).frame(width: 680, height: 600)
            case .tmdb: TMDBKeySheet()
            case .tracking: TrackingSettingsView(onBack: { connection = nil }).frame(width: 680, height: 600)
            }
        }
    }

    private var folderContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    BackDroplet()
                    if folder.logoURL.isEmpty { SectionTitle(folder.title) }
                    else { TitleLogo(title: folder.title, logo: folder.logoURL, box: CGSize(width: 200, height: 62), titleSize: 24) }
                    Spacer()
                    if let previewURL {
                        Button(preview.player == nil ? "Play folder video" : "Close video") {
                            if preview.player != nil { preview.stop() }
                            else {
                                PlayerBridge.shared.stop()
                                preview.play(previewURL)
                            }
                        }
                    }
                    Menu("Source settings") {
                        Button("Addons") { connection = .addons }
                        Button("TMDB") { connection = .tmdb }
                        Button("Tracking") { connection = .tracking }
                    }
                }
                if let player = preview.player {
                    NativeAVPlayerSurface(player: player, label: folder.title).frame(height: 230)
                } else if !folder.backdropURL.isEmpty {
                    CachedImage(url: URL(string: folder.backdropURL), targetSize: CGSize(width: 1000, height: 230)) {
                        Theme.surface
                    } failure: { Color.clear }
                    .frame(height: 230)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.artwork))
                    .accessibilityHidden(true)
                }
                if folder.sources.isEmpty { Text("This folder has no sources. Add one in Edit collection.").foregroundStyle(Theme.ink2) }
                if !usesRows {
                    Picker("Source", selection: $browsing.selected) {
                        if showAll { Text("All sources").tag(-1) }
                        ForEach(folder.sources.indices, id: \.self) { Text(folder.sources[$0].title).tag($0) }
                    }.pickerStyle(.menu)
                }
                if browsing.selected == -1 && !usesRows && showAll {
                    CollectionAllSourcesSection(sources: folder.sources, query: browsing.query(for: -1))
                        .id("all:\(folder.hashValue):\(settings.activeProfileID?.uuidString ?? "guest"):\(addons.addons.hashValue):\(enrichment.settings.hashValue):\(credentials.credentials.traktClientID)")
                }
                ForEach(folder.sources.indices, id: \.self) { index in
                    if usesRows || browsing.selected == index {
                        CollectionSourceSection(source: folder.sources[index], rows: usesRows,
                                                query: browsing.query(for: index),
                                                offset: browsing.rows[.shelf(String(index))])
                            .id("\(index):\(folder.sources[index].hashValue):\(settings.activeProfileID?.uuidString ?? "guest"):\(addons.addons.hashValue):\(enrichment.settings.hashValue):\(credentials.credentials.traktClientID)")
                    }
                }
            }.padding(24)
        }
    }
}

private struct CollectionSourceSection: View {
    let source: CollectionSourceDefinition
    let rows: Bool
    @StateObject private var loader = CollectionSourceLoader()
    @Binding var query: String
    let offset: BrowseHorizontalScrollMemory
    @State private var request = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionTitle(source.title)
            TextField("Filter loaded titles", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
            if rows {
                ScrollView(.horizontal) { LazyHStack(alignment: .top, spacing: 16) { cards } }
                    .restoreHorizontalBrowseScroll(offset)
            }
            else { LazyVGrid(columns: [GridItem(.adaptive(minimum: 158, maximum: 176), spacing: 16)], alignment: .leading, spacing: 22) { cards } }
            if loader.loading { ProgressView().accessibilityLabel("Loading source") }
            if let error = loader.error { Text(error).foregroundStyle(Theme.ink2) }
            if loader.hasMore && !loader.loading {
                PillButton(title: loader.error == nil ? "Load more" : "Retry", height: 32) { request &+= 1 }
            }
            if !loader.loading && loader.items.isEmpty && loader.error == nil { Text("No titles in this source.").foregroundStyle(Theme.ink2) }
        }.task(id: request) { await loader.load(source) }.onDisappear { loader.reset() }
    }
    private var cards: some View { CollectionTitleCards(items: loader.items.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) }
}

private struct CollectionTitleCards: View {
    let items: [MediaItem]
    var body: some View {
        ForEach(items, id: \.self) { item in
            NavigationLink(value: item) {
                VStack(alignment: .leading, spacing: 8) {
                    CollectionPosterArtwork(item: item)
                    Text(item.name).font(FFont.body).foregroundStyle(Theme.ink).lineLimit(2)
                }.frame(width: 158)
            }.buttonStyle(.plain).accessibilityLabel("Open \(item.name)")
        }
    }
}

private struct CollectionPosterArtwork: View {
    let item: MediaItem
    @State private var hovered = false
    @Environment(\.isFocused) private var focused
    private let size = CGSize(width: 158, height: 237)

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.artwork)
        CachedImage(url: item.poster.flatMap { URL(string: $0) }, contentMode: .fill, targetSize: size,
                    placeholder: { Theme.surface }, failure: { Theme.surface })
            .customPoster(for: item, on: .collections, size: size)
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .catalogArtwork(shape, surface: .posters, highlighted: hovered || focused)
            .onHover { hovered = $0 }
    }
}

private struct CollectionAllSourcesSection: View {
    @StateObject private var loader: CollectionFolderLoader
    @Binding var query: String
    @State private var request = 0
    init(sources: [CollectionSourceDefinition], query: Binding<String>) {
        _loader = StateObject(wrappedValue: CollectionFolderLoader(sources: sources))
        _query = query
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            TextField("Filter loaded titles", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 158, maximum: 176), spacing: 16)], alignment: .leading, spacing: 22) {
                CollectionTitleCards(items: loader.items.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) })
            }
            if loader.loading { ProgressView() }
            if let error = loader.error { Text(error).foregroundStyle(Theme.ink2) }
            if !loader.loading && loader.items.isEmpty && loader.error == nil { Text("No titles in these sources.").foregroundStyle(Theme.ink2) }
            if loader.hasMore && !loader.loading { PillButton(title: loader.error == nil ? "Load more" : "Retry", height: 32) { request &+= 1 } }
        }.task(id: request) { await loader.load() }.onDisappear { loader.reset() }
    }
}

private struct CollectionJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct CollectionTransferSheet: View {
    let storageFile: URL
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var exporting = false
    @State private var document = CollectionJSONDocument(data: Data())
    @State private var text = ""
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionTitle("Import / export collections.")
            Text("Import adds collections to this profile. Existing collections are kept; duplicate IDs become copies.").font(FFont.caption)
            HStack {
                PillButton(title: "Open JSON file", height: 32) { importing = true }
                PillButton(title: "Save JSON file", height: 32) {
                    do { document = CollectionJSONDocument(data: try CollectionStore.shared.exportDefinitions()); exporting = true }
                    catch { self.error = error.localizedDescription }
                }
            }
            TextEditor(text: $text).font(.system(.body, design: .monospaced)).frame(minHeight: 300)
            if let error { Text(error).foregroundStyle(Theme.ink2) }
            HStack {
                PillButton(title: "Export JSON", height: 32) {
                    do { text = String(decoding: try CollectionStore.shared.exportDefinitions(), as: UTF8.self) }
                    catch { self.error = error.localizedDescription }
                }
                PillButton(title: "Import JSON", height: 32) {
                    do { try CollectionStore.shared.importDefinitions(Data(text.utf8), expectedFile: storageFile); dismiss() }
                    catch { self.error = error.localizedDescription }
                }.disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
                PillButton(title: "Done", height: 32) { dismiss() }
            }
        }.padding(24).frame(width: 680, height: 580).background(Theme.canvas)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= 5_000_000 else { throw CollectionDefinitionError.invalid("Collection import is limited to 5 MB.") }
                text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            } catch { self.error = error.localizedDescription }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .json, defaultFilename: "collections") { result in
            if case .failure(let failure) = result { error = failure.localizedDescription }
        }
    }
}

private enum CollectionConnection: String, Identifiable { case addons, tmdb, tracking; var id: String { rawValue } }

/// Share the pipeline's original bytes, while keeping the two rendered
/// representations distinct even when the cover and focus URLs coincide.
struct CollectionFolderArtworkRequest: Hashable, Sendable {
    enum Mode: Hashable, Sendable { case still, focused }
    let url: URL
    let mode: Mode
    let scale: CGFloat
    let profileRevision: UInt64

    func representation(of source: CGImageBox) -> CGImageBox {
        switch mode {
        case .still: CGImageBox(source.image)
        case .focused: source
        }
    }
}

private struct FolderArtwork: View {
    let request: CollectionFolderArtworkRequest
    @State private var box: CGImageBox?

    var body: some View {
        GeometryReader { geo in
            if let box {
                CatalogArtworkFrames(box: box) { frame in
                    Image(decorative: frame, scale: request.scale)
                        .resizable().aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                }
                .environment(\.playsCatalogAnimation, request.mode == .focused)
            }
        }
        .allowsHitTesting(false)
        .task(id: request) {
            let size = CGSize(width: 240, height: 360)
            guard let source = await ImagePipeline.shared.imageBox(for: request.url, targetSize: size, scale: request.scale),
                  !Task.isCancelled, !ArtworkVisibility.shared.suspended,
                  request.profileRevision == ArtworkVisibility.shared.profileRevision else { return }
            box = request.representation(of: source)
        }
        .onDisappear { box = nil }
    }
}

struct CollectionFolderTile: View {
    let folder: CollectionFolderDefinition
    @Environment(\.isFocused) private var focused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.screenIsActive) private var active
    @Environment(\.artworkIsVisible) private var tabVisible
    @Environment(\.artworkPhase) private var phase
    @Environment(\.scenePhase) private var scene
    @Environment(\.catalogCardStyle) private var style
    @Environment(\.displayScale) private var scale
    @State private var hovered = false
    private var animatedURL: URL? {
        let highlighted = focused || hovered
        let allowed = (style.animatedArtwork ?? .always).permits(highlighted: highlighted)
        return folder.focusedArtworkURL(active: active && scene == .active && highlighted && allowed,
                                        reduceMotion: reduceMotion)
    }

    @ViewBuilder private func artwork(_ url: URL?, mode: CollectionFolderArtworkRequest.Mode) -> some View {
        let visibility = ArtworkVisibility.shared
        if let url, phase != .covered, phase != .released,
           ArtworkRetention.permitsView(tab: tabVisible, screenActive: active, suspended: visibility.suspended,
                                        offscreenHost: visibility.offscreenHost) {
            let request = CollectionFolderArtworkRequest(url: url, mode: mode, scale: scale,
                                                         profileRevision: visibility.profileRevision)
            FolderArtwork(request: request).id(request)
        }
    }
    private var ratio: CGFloat { ["landscape", "wide"].contains(folder.tileShape) ? 16 / 9 : folder.tileShape == "square" ? 1 : 2 / 3 }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                Theme.surface
                if folder.coverImageURL.isEmpty && folder.coverEmoji.isEmpty {
                    Image(systemName: "folder.fill").font(.system(size: 40)).foregroundStyle(Theme.accent)
                }
                artwork(folder.stillArtworkURL, mode: .still)
                if !folder.coverEmoji.isEmpty { Text(folder.coverEmoji).font(.system(size: 44)) }
                artwork(animatedURL, mode: .focused)
            }.aspectRatio(ratio, contentMode: .fit).clipped().clipShape(RoundedRectangle(cornerRadius: Radius.artwork))
            if !folder.hideTitle { Text(folder.title).font(FFont.body).foregroundStyle(Theme.ink).lineLimit(2) }
            Text("\(folder.sources.count) sources").font(FFont.caption).foregroundStyle(Theme.ink2)
        }
        .onHover { hovered = $0 }
        .onDisappear { hovered = false }
        .onChange(of: active) { _, visible in if !visible { hovered = false } }
        .accessibilityElement(children: .ignore).accessibilityLabel("Open folder \(folder.title), \(folder.sources.count) sources")
    }
}
