import SwiftUI
import AVFoundation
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

private struct CollectionSourceEditor: View {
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
    }

    @Environment(\.scenePhase) private var scenePhase
    private var previewURL: URL? {
        guard let url = URL(string: folder.videoURL), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return nil }
        return url
    }
    @State private var selected = -1
    @ObservedObject private var display = LibraryDisplaySettings.shared
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var enrichment = EnrichmentStore.shared
    @ObservedObject private var addons = AddonStore.shared
    @ObservedObject private var credentials = TrackingCredentialStore.shared
    private var usesRows: Bool { viewMode == "ROWS" || (viewMode == "FOLLOW_LAYOUT" && display.layoutMode == .horizontal) }
    var body: some View {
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
                    Picker("Source", selection: $selected) {
                        if showAll { Text("All sources").tag(-1) }
                        ForEach(folder.sources.indices, id: \.self) { Text(folder.sources[$0].title).tag($0) }
                    }.pickerStyle(.menu)
                }
                if selected == -1 && !usesRows && showAll {
                    CollectionAllSourcesSection(sources: folder.sources)
                        .id("all:\(folder.hashValue):\(settings.activeProfileID?.uuidString ?? "guest"):\(addons.addons.hashValue):\(enrichment.settings.hashValue):\(credentials.credentials.traktClientID)")
                }
                ForEach(folder.sources.indices, id: \.self) { index in
                    if usesRows || selected == index {
                        CollectionSourceSection(source: folder.sources[index], rows: usesRows)
                            .id("\(index):\(folder.sources[index].hashValue):\(settings.activeProfileID?.uuidString ?? "guest"):\(addons.addons.hashValue):\(enrichment.settings.hashValue):\(credentials.credentials.traktClientID)")
                    }
                }
            }.padding(24)
        }.background(Theme.canvas)
        .onAppear { if !showAll { selected = 0 } }
        .onDisappear { preview.stop() }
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
}

private struct CollectionSourceSection: View {
    let source: CollectionSourceDefinition
    let rows: Bool
    @StateObject private var loader = CollectionSourceLoader()
    @State private var query = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionTitle(source.title)
            TextField("Filter loaded titles", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
            if rows { ScrollView(.horizontal) { LazyHStack(alignment: .top, spacing: 16) { cards } } }
            else { LazyVGrid(columns: [GridItem(.adaptive(minimum: 158, maximum: 176), spacing: 16)], alignment: .leading, spacing: 22) { cards } }
            if loader.loading { ProgressView().accessibilityLabel("Loading source") }
            if let error = loader.error { Text(error).foregroundStyle(Theme.ink2) }
            if loader.hasMore && !loader.loading {
                PillButton(title: loader.error == nil ? "Load more" : "Retry", height: 32) { Task { await loader.load(source) } }
            }
            if !loader.loading && loader.items.isEmpty && loader.error == nil { Text("No titles in this source.").foregroundStyle(Theme.ink2) }
        }.task { await loader.load(source) }.onDisappear { loader.reset() }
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
    @State private var query = ""
    init(sources: [CollectionSourceDefinition]) { _loader = StateObject(wrappedValue: CollectionFolderLoader(sources: sources)) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            TextField("Filter loaded titles", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: 320)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 158, maximum: 176), spacing: 16)], alignment: .leading, spacing: 22) {
                CollectionTitleCards(items: loader.items.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) })
            }
            if loader.loading { ProgressView() }
            if let error = loader.error { Text(error).foregroundStyle(Theme.ink2) }
            if !loader.loading && loader.items.isEmpty && loader.error == nil { Text("No titles in these sources.").foregroundStyle(Theme.ink2) }
            if loader.hasMore && !loader.loading { PillButton(title: loader.error == nil ? "Load more" : "Retry", height: 32) { Task { await loader.load() } } }
        }.task { await loader.load() }.onDisappear { loader.reset() }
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

struct CollectionFolderTile: View {
    let folder: CollectionFolderDefinition
    @Environment(\.isFocused) private var focused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @State private var animatedImage: NSImage?
    @State private var loadedURL: URL?
    private var animatedURL: URL? {
        folder.focusedArtworkURL(active: focused || hovered, reduceMotion: reduceMotion)
    }
    private var ratio: CGFloat { ["landscape", "wide"].contains(folder.tileShape) ? 16 / 9 : folder.tileShape == "square" ? 1 : 2 / 3 }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                Theme.surface
                if !folder.coverImageURL.isEmpty {
                    AsyncImage(url: URL(string: folder.coverImageURL)) { image in image.resizable().aspectRatio(contentMode: .fill) } placeholder: { Theme.surface }
                }
                if !folder.coverEmoji.isEmpty { Text(folder.coverEmoji).font(.system(size: 44)) }
                else if folder.coverImageURL.isEmpty { Image(systemName: "folder.fill").font(.system(size: 40)).foregroundStyle(Theme.accent) }
                if let animatedImage, let loadedURL, loadedURL == animatedURL {
                    GeometryReader { geo in
                        FolderGIF(image: animatedImage)
                            .aspectRatio(animatedImage.size, contentMode: .fill)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                    }.allowsHitTesting(false)
                }
            }.aspectRatio(ratio, contentMode: .fit).clipped().clipShape(RoundedRectangle(cornerRadius: Radius.artwork))
            if !folder.hideTitle { Text(folder.title).font(FFont.body).foregroundStyle(Theme.ink).lineLimit(2) }
            Text("\(folder.sources.count) sources").font(FFont.caption).foregroundStyle(Theme.ink2)
        }
        .onHover { hovered = $0 }
        .task(id: animatedURL) {
            loadedURL = nil
            animatedImage = nil
            guard let url = animatedURL else { return }
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled, let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode), data.starts(with: Data("GIF8".utf8)),
                      let image = NSImage(data: data), image.size.width > 0, image.size.height > 0 else { return }
                animatedImage = image
                loadedURL = url
            } catch { /* Continue displaying the folder cover. */ }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Open folder \(folder.title), \(folder.sources.count) sources")
    }
}

private struct FolderGIF: NSViewRepresentable {
    let image: NSImage
    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = true
        return view
    }
    func updateNSView(_ view: NSImageView, context: Context) {
        if view.image !== image { view.image = image }
    }
    static func dismantleNSView(_ view: NSImageView, coordinator: ()) {
        view.animates = false
        view.image = nil
    }
}
