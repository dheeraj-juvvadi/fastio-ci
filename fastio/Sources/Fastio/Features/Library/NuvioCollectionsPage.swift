// CollectionManagementScreen.kt and CollectionEditorScreen.kt, adapted for
// profile-scoped native storage. See Notices/NuvioDesktop.
import AppKit
import SwiftUI

struct NuvioCollectionsPage: View {
    let scale: CGFloat
    let onBack: () -> Void

    @ObservedObject private var store = CollectionStore.shared
    @State private var selectedID: String?
    @State private var offsets = LibraryVerticalOffsets()
    @State private var editor: Draft?
    @State private var pendingDelete: UserCollection?
    @State private var transfer = false
    @State private var message: String?
    @State private var folderRoute: CollectionFolderRoute?
    @State private var title: MediaItem?

    private struct Draft {
        let value: UserCollection
        let creating: Bool
        let file: URL
    }

    var body: some View {
        Group {
            if let editor {
                NuvioCollectionEditor(draft: editor.value, creating: editor.creating,
                                      storageFile: editor.file, scale: scale, onBack: { self.editor = nil })
                    .id(editor.value.id)
            } else if let selectedID, let collection = store.collection(id: selectedID) {
                detail(collection)
            } else {
                manager
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(Theme.ink).background(Theme.canvas)
        .nuvioImmersivePage()
        .onChange(of: store.currentFile) { _, _ in
            offsets = LibraryVerticalOffsets()
            editor = nil
            pendingDelete = nil
            selectedID = nil
            message = nil
            transfer = false
            folderRoute = nil
            title = nil
        }
        .sheet(isPresented: $transfer) { CollectionTransferSheet(storageFile: store.currentFile) }
        .sheet(item: $title) { item in
            DetailSheetPage { NavigationStack { DetailScreen(item: item) } }
        }
        .sheet(isPresented: Binding(get: { folderRoute != nil }, set: { if !$0 { folderRoute = nil } })) {
            if let route = folderRoute {
                DetailSheetPage {
                    NavigationStack {
                        CollectionFolderScreen(folder: route.folder, viewMode: route.viewMode, showAll: route.showAll)
                            .navigationDestination(for: MediaItem.self) { item in DetailScreen(item: item) }
                    }
                }
            }
        }
        .alert("Delete collection?", isPresented: Binding(get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }), presenting: pendingDelete) { target in
            Button("Delete", role: .destructive) { store.delete(id: target.id) }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text("“\(target.title)” and its folders will be removed. Saved titles and history will be kept.")
        }
    }

    private var manager: some View {
        let ordered = store.ordered
        let folders = ordered.reduce(0) { $0 + $1.folders.count }
        return VStack(alignment: .leading, spacing: 16 * scale) {
            NuvioBrowseHeader(title: "Collections", scale: scale, back: onBack) {
                NuvioBrowseIcon(symbol: "doc.on.doc", title: "Copy collections as JSON", scale: scale, action: copy)
                NuvioBrowseIcon(symbol: "clipboard", title: "Import or export collections", scale: scale) { transfer = true }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12 * scale) {
                    Text("\(ordered.count) \(ordered.count == 1 ? "collection" : "collections"), \(folders) \(folders == 1 ? "folder" : "folders")")
                        .foregroundStyle(Theme.ink3).font(NuvioDesktop.font(15 * scale))
                        .frame(maxWidth: .infinity, alignment: .leading).collectionTile(scale)
                    if let notice = store.persistenceError ?? message {
                        HStack {
                            Text(notice).font(NuvioDesktop.font(14 * scale)).foregroundStyle(Theme.ink2)
                            Spacer()
                            if store.persistenceError == nil {
                                Button("Dismiss") { message = nil }.buttonStyle(.plain)
                            }
                        }
                    }
                    Button {
                        editor = Draft(value: UserCollection(title: ""), creating: true, file: store.currentFile)
                    } label: {
                        NuvioBrowsePrimaryLabel(title: "New Collection", scale: scale)
                    }.buttonStyle(.plain).padding(.bottom, 24 * scale)
                    if ordered.isEmpty {
                        NuvioBrowseCard(title: "No collections yet", message: "Create one to organize your catalogs.",
                                        scale: scale, symbol: "folder.fill")
                    } else {
                        ForEach(ordered) { collection in row(collection) }
                    }
                }
                .padding(.horizontal, 16 * scale).padding(.bottom, 32 * scale)
            }
            .restoreBrowseScroll(offsets.memory(for: .collections))
        }
        .onExitCommand(perform: onBack)
    }

    private func copy() {
        do {
            let data = try store.exportDefinitions()
            let board = NSPasteboard.general
            board.clearContents()
            message = board.setString(String(decoding: data, as: UTF8.self), forType: .string)
                ? "Collections copied to the clipboard." : "Couldn’t copy collections."
        } catch { message = error.localizedDescription }
    }

    private func row(_ collection: UserCollection) -> some View {
        HStack(spacing: 10 * scale) {
            Button { selectedID = collection.id } label: {
                HStack(spacing: 16 * scale) {
                    Image(systemName: collection.pinToTop ? "pin.fill" : "folder.fill")
                        .font(.system(size: 24 * scale)).foregroundStyle(Theme.ink3)
                    VStack(alignment: .leading, spacing: 5 * scale) {
                        Text(collection.title).font(NuvioDesktop.font(16 * scale, .semibold)).lineLimit(2)
                        Text("\(collection.items.count) saved · \(collection.folders.count) folders")
                            .font(NuvioDesktop.font(14 * scale)).foregroundStyle(Theme.ink3)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
            NuvioBrowseIcon(symbol: "pencil", title: "Edit \(collection.title)", scale: scale) { edit(collection) }
            Menu {
                Button(collection.pinToTop ? "Unpin" : "Pin above catalogs") {
                    store.setPinned(!collection.pinToTop, id: collection.id)
                }
                Button("Move up") { store.moveWithinGroup(id: collection.id, by: -1) }
                Button("Move down") { store.moveWithinGroup(id: collection.id, by: 1) }
                Divider()
                Button("Delete…", role: .destructive) { pendingDelete = collection }
            } label: {
                Image(systemName: "ellipsis").frame(width: 40 * scale, height: 40 * scale)
            }.buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel("More actions for \(collection.title)")
        }
        .collectionTile(scale)
    }

    private func edit(_ collection: UserCollection) {
        editor = Draft(value: collection, creating: false, file: store.currentFile)
    }

    private func detail(_ collection: UserCollection) -> some View {
        VStack(spacing: 16 * scale) {
            NuvioBrowseHeader(title: collection.title, scale: scale, back: { selectedID = nil }) {
                NuvioBrowseIcon(symbol: "pencil", title: "Edit collection", scale: scale) { edit(collection) }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16 * scale) {
                    if let url = NuvioCollectionEditor.artURL(collection.backdropImageUrl) {
                        CachedImage(url: url, contentMode: .fill, targetSize: CGSize(width: 1280, height: 300),
                                    placeholder: { Theme.surface }, failure: { Theme.surface })
                            .frame(maxWidth: .infinity).frame(height: 210 * scale)
                            .clipShape(RoundedRectangle(cornerRadius: 18 * scale))
                    }
                    if let description = collection.description, !description.isEmpty {
                        Text(description).font(NuvioDesktop.font(15 * scale)).foregroundStyle(Theme.ink2)
                    }
                    if collection.folders.isEmpty && collection.items.isEmpty {
                        NuvioBrowseCard(title: "This collection is empty", message: "Add a folder or save a title here.",
                                        scale: scale, symbol: "folder.fill", actionLabel: "Edit collection",
                                        action: { edit(collection) })
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160 * scale, maximum: 220 * scale),
                                                 spacing: 12 * scale, alignment: .top)], spacing: 18 * scale) {
                        ForEach(collection.folders) { folder in
                            Button {
                                folderRoute = CollectionFolderRoute(folder: folder, viewMode: collection.viewMode,
                                                                    showAll: collection.showAllTab)
                            } label: { CollectionFolderTile(folder: folder) }.buttonStyle(.plain)
                        }
                        ForEach(collection.items, id: \.displayKey) { item in
                            HomePosterCard(item: item.mediaItem, width: 158 * scale,
                                onOpenDetails: { title = $0 }, onPlay: { title = $0 })
                                .contextMenu {
                                    Button("Remove from collection", role: .destructive) {
                                        store.remove(id: item.id, type: item.type, from: collection.id)
                                    }
                                }
                        }
                    }.environment(\.nuvioBrowseGrid, true)
                }.padding(.horizontal, 16 * scale).padding(.bottom, 32 * scale)
            }
            .restoreBrowseScroll(offsets.memory(for: .collections, collection: collection.id))
        }.onExitCommand { selectedID = nil }
    }
}

private extension View {
    func collectionTile(_ scale: CGFloat) -> some View {
        padding(18 * scale)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20 * scale, style: .circular))
    }
}

struct NuvioCollectionEditor: View {
    @State var draft: UserCollection
    let creating: Bool
    let storageFile: URL
    let scale: CGFloat
    let onBack: () -> Void
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    static func artURL(_ raw: String?) -> URL? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
              let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private var artwork: Binding<String> {
        Binding(get: { draft.backdropImageUrl ?? "" }, set: { draft.backdropImageUrl = $0.isEmpty ? nil : $0 })
    }

    var body: some View {
        VStack(spacing: 12 * scale) {
            NuvioBrowseHeader(title: creating ? "New Collection" : "Edit Collection", scale: scale, back: onBack) {
                EmptyView()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12 * scale) {
                    field("Collection name", $draft.title).focused($nameFocused)
                    field("Backdrop image URL (optional)", artwork)
                    toggle("Pin Above Catalogs", "Show this collection above regular Home catalogs.", $draft.pinToTop)
                    modes
                    if draft.viewMode != "ROWS" {
                        toggle("Show “All” Tab", "Combine all catalogs into one tab.", $draft.showAllTab)
                    }
                    HStack {
                        Text("Folders").font(NuvioDesktop.font(13 * scale, .semibold)).foregroundStyle(Theme.ink3)
                        Spacer()
                        Button("Add Folder", systemImage: "plus") {
                            draft.folders.append(CollectionFolderDefinition())
                        }
                        .font(NuvioDesktop.font(15 * scale, .semibold)).buttonStyle(.plain)
                    }.frame(height: 44 * scale)
                    if draft.folders.isEmpty {
                        NuvioBrowseCard(title: "No folders yet", message: "Add one to get started.", scale: scale)
                    }
                    ForEach($draft.folders) { $folder in
                        folderView($folder).collectionTile(scale)
                    }
                    if !creating || draft.description != nil {
                        field("Description (optional)", Binding(get: { draft.description ?? "" },
                              set: { draft.description = $0.isEmpty ? nil : $0 }))
                    }
                    if let error {
                        Text(error).font(NuvioDesktop.font(14 * scale)).foregroundStyle(Theme.error)
                    }
                }
                .padding(.horizontal, 16 * scale)
            }
            Button(action: save) {
                NuvioBrowsePrimaryLabel(title: creating ? "Create Collection" : "Save Changes", scale: scale)
            }
            .buttonStyle(.plain)
            .disabled(draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .opacity(draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
            .padding(.horizontal, 16 * scale).padding(.bottom, 12 * scale)
            .keyboardShortcut(.return, modifiers: .command)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.canvas).foregroundStyle(Theme.ink)
        .onExitCommand(perform: onBack)
        .onAppear { if !SnapshotHarness.isActive { nameFocused = true } }
    }

    private var modes: some View {
        VStack(alignment: .leading, spacing: 14 * scale) {
            Text("View Mode").font(NuvioDesktop.font(16 * scale))
            HStack(spacing: 8 * scale) {
                mode("Tabs", key: "TABBED_GRID")
                mode("Rows", key: "ROWS")
                if !creating { mode("Follow Library", key: "FOLLOW_LAYOUT") }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).collectionTile(scale)
    }

    private func mode(_ name: String, key: String) -> some View {
        let active = draft.viewMode == key
        let shape = RoundedRectangle(cornerRadius: 8 * scale, style: .circular)
        return Button { draft.viewMode = key } label: {
            HStack(spacing: 6 * scale) {
                if active { Image(systemName: "checkmark").font(.system(size: 13 * scale)) }
                Text(name).font(NuvioDesktop.font(14 * scale, .semibold)).lineLimit(1)
            }
            .padding(.horizontal, 14 * scale).frame(height: 32 * scale)
            .background(active ? Theme.focusBackground : Color.clear, in: shape)
            .overlay { shape.strokeBorder(active ? Color.clear : Theme.ink3.opacity(0.5)) }
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
    }

    private func toggle(_ title: String, _ detail: String, _ value: Binding<Bool>) -> some View {
        Button { value.wrappedValue.toggle() } label: {
            HStack(spacing: 20 * scale) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(NuvioDesktop.font(16 * scale))
                    Text(detail).font(NuvioDesktop.font(14 * scale)).foregroundStyle(Theme.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }.multilineTextAlignment(.leading)
                Spacer()
                NuvioSwitchFace(isOn: value.wrappedValue).scaleEffect(scale)
                    .frame(width: 52 * scale, height: 32 * scale)
            }
            .contentShape(Rectangle()).frame(minHeight: 48 * scale)
        }.buttonStyle(.plain).collectionTile(scale)
            .accessibilityRepresentation { Toggle(title, isOn: value) }
    }

    private func field(_ label: String, _ value: Binding<String>) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12 * scale, style: .circular)
        return TextField("", text: value, prompt: Text(label).foregroundColor(Theme.ink3))
            .accessibilityLabel(label)
            .textFieldStyle(.plain).font(NuvioDesktop.font(15 * scale))
            .padding(.horizontal, 16 * scale).frame(height: 56 * scale)
            .background(Theme.raised2, in: shape)
            .overlay {
                if label == "Collection name" && nameFocused {
                    shape.strokeBorder(Theme.accent, lineWidth: 2 * scale).allowsHitTesting(false)
                }
            }
    }

    private func folderView(_ folder: Binding<CollectionFolderDefinition>) -> some View {
        let id = folder.wrappedValue.id
        return VStack(alignment: .leading, spacing: 16 * scale) {
            HStack(spacing: 8 * scale) {
                field("Folder name", folder.title)
                Button("Move folder up", systemImage: "arrow.up") {
                    guard let index = draft.folders.firstIndex(where: { $0.id == id }), index > 0 else { return }
                    draft.folders.swapAt(index, index - 1)
                }.disabled(draft.folders.first?.id == id)
                Button("Remove folder", systemImage: "trash", role: .destructive) {
                    draft.folders.removeAll { $0.id == id }
                }
            }.labelStyle(.iconOnly)
            DisclosureGroup("Folder appearance") {
                VStack(alignment: .leading, spacing: 8 * scale) {
                    field("Cover image URL", folder.coverImageURL)
                    field("Focus GIF URL", folder.focusGIFURL)
                    Toggle("Animate focused artwork", isOn: folder.focusGIFEnabled)
                    field("Folder backdrop URL", folder.backdropURL)
                    field("Folder video URL", folder.videoURL)
                    field("Folder title logo URL", folder.logoURL)
                    field("Cover emoji", folder.coverEmoji)
                    Picker("Tile shape", selection: folder.tileShape) {
                        Text("Poster").tag("poster")
                        Text("Landscape").tag("landscape")
                        Text("Square").tag("square")
                    }
                    Toggle("Hide folder title", isOn: folder.hideTitle)
                }
            }
            ForEach(folder.wrappedValue.sources.indices, id: \.self) { index in
                CollectionSourceEditor(source: source(folder, index))
                HStack {
                    Button("Move source up") {
                        guard index > 0, folder.wrappedValue.sources.indices.contains(index) else { return }
                        folder.wrappedValue.sources.swapAt(index, index - 1)
                    }.disabled(index == 0)
                    Button("Remove source", role: .destructive) {
                        if folder.wrappedValue.sources.indices.contains(index) { folder.wrappedValue.sources.remove(at: index) }
                    }
                }
                Divider()
            }
            Button("Add source", systemImage: "plus") { folder.wrappedValue.sources.append(CollectionSourceDefinition()) }
        }.font(NuvioDesktop.font(14 * scale))
    }

    private func source(_ folder: Binding<CollectionFolderDefinition>, _ index: Int) -> Binding<CollectionSourceDefinition> {
        Binding(get: {
            let sources = folder.wrappedValue.sources
            return sources.indices.contains(index) ? sources[index] : CollectionSourceDefinition()
        }, set: { value in
            if folder.wrappedValue.sources.indices.contains(index) { folder.wrappedValue.sources[index] = value }
        })
    }

    private func save() {
        var value = draft
        value.title = value.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = artwork.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.isEmpty || Self.artURL(url) != nil else {
            error = "Enter an HTTP or HTTPS address for the backdrop."
            return
        }
        value.backdropImageUrl = url.isEmpty ? nil : url
        do {
            if creating { try CollectionStore.shared.createDefinition(value, expectedFile: storageFile) }
            else { try CollectionStore.shared.updateDefinition(value, expectedFile: storageFile) }
            onBack()
        } catch { self.error = error.localizedDescription }
    }
}
