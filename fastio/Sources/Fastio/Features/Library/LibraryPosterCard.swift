import SwiftUI

struct LibraryPosterCard: View {
    let item: MediaItem
    var width: CGFloat? = nil
    var posterSurface: CustomPosterSurface = .library
    var isWatched = false
    var isSaved = true
    let status: String
    var collections: [UserCollection] = []
    var focus: FocusState<String?>.Binding
    var onOpen: () -> Void
    var onPlay: () -> Void
    var onMove: (MoveCommandDirection) -> Void
    var onToggleLibrary: () -> Void
    var onToggleWatched: () -> Void
    var onToggleCollection: (String) -> Void
    var onCreateCollection: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.screenIsActive) private var screenIsActive
    @ObservedObject private var settings = Settings.shared
    @State private var hovered = false

    private var key: String { "\(item.type.rawValue):\(item.id)" }
    private var focused: Bool { focus.wrappedValue == key }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button(action: onOpen) { artwork }
                .buttonStyle(.plain)
                .focused(focus, equals: key)
                .focusEffectDisabled()
                .onMoveCommand(perform: onMove)
                .onKeyPress(keys: [.return], phases: [.down]) { key in
                    if key.modifiers.contains(.command) { onPlay() } else { onOpen() }
                    return .handled
                }
                .onKeyPress(keys: [.space], phases: [.down]) { _ in onToggleWatched(); return .handled }
                .accessibilityAction(named: Text("Play"), onPlay)
                .accessibilityAction(named: Text(isWatched ? "Mark unwatched" : "Mark watched"), onToggleWatched)
                .accessibilityLabel("\(item.name), \(status)")
                .accessibilityHint("Return opens details. Command-Return plays. Space toggles watched.")
                .accessibilityAction(named: Text(isSaved ? "Remove from library" : "Add to library"), onToggleLibrary)
                .accessibilityAction(named: Text("New collection"), onCreateCollection)
                .help("\(item.name) · \(status)")
                .overlay {
                    if hovered && screenIsActive {
                        Droplet(icon: "play.fill", size: 40, accessibilityTitle: "Play \(item.name)", action: onPlay)
                            .environment(\.artContext, true)
                            .transition(.opacity)
                    }
                }
                .catalogArtwork(RoundedRectangle(cornerRadius: Radius.artwork), surface: .posters, highlighted: hovered || focused)
                .posterTilt(RoundedRectangle(cornerRadius: Radius.artwork))
                .fFocusRing(RoundedRectangle(cornerRadius: Radius.artwork + 2), isFocused: focused)
                .onChange(of: screenIsActive) { _, active in if !active { hovered = false } }
                .onHover { hovered = $0 }
                .fMotion(Motion.snap, value: hovered)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(FFont.body.weight(.medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(status)
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .accessibilityHidden(true)
        }
        .frame(width: width, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu { menu }
    }

    private var artwork: some View {
        Rectangle().fill(Theme.surface)
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                if screenIsActive {
                    posterImage
                        .customPoster(for: item, on: posterSurface, size: CGSize(width: width ?? 176, height: (width ?? 176) * 1.5))
                }
            }
            .posterPreview(item: item, hovered: hovered && screenIsActive, preferences: settings.posters.previews, profile: settings.activeProfileID)
            .clipShape(RoundedRectangle(cornerRadius: Radius.artwork))
    }

    @ViewBuilder private var posterImage: some View {
        let fallbackURL = (item.poster ?? item.background).flatMap(URL.init(string:))
        let targetSize = CGSize(width: width ?? 176, height: (width ?? 176) * 1.5)
        if settings.posters.artSource == .pictorium {
            PictoriumPosterArt(item: item, fallbackURL: fallbackURL, targetSize: targetSize,
                               instance: settings.posters.pictoriumInstance,
                               language: EnrichmentStore.shared.settings.tmdbLanguage)
                .environment(\.screenIsActive, screenIsActive && !reduceMotion)
        } else {
            CachedImage(url: fallbackURL, contentMode: .fill, targetSize: targetSize,
                        placeholder: {
                            if reduceMotion { Theme.surface }
                            else { HomeShimmer(corner: Radius.artwork) }
                        },
                        failure: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.name).jbs(15, .semibold).lineLimit(4)
                                    .foregroundStyle(Theme.ink)
                                Text(joined([libraryDisplayTitle(item.type.rawValue), item.year.map(String.init)]) ?? "")
                                    .font(FFont.caption).foregroundStyle(Theme.ink2)
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                            .background(Theme.raised)
                        })
        }
    }

    private var menu: some View {
        Group {
            Button("Play", systemImage: "play.fill", action: onPlay)
            Button(isWatched ? "Mark unwatched" : "Mark watched", systemImage: "checkmark", action: onToggleWatched)
            Button(isSaved ? "Remove from library" : "Add to library",
                   systemImage: isSaved ? "minus.circle" : "plus.circle", action: onToggleLibrary)
            Menu("Add to collection", systemImage: "rectangle.stack.badge.plus") {
                ForEach(collections) { collection in
                    Button { onToggleCollection(collection.id) } label: {
                        if collection.contains(id: item.id, type: item.type.rawValue) {
                            Label(collection.title, systemImage: "checkmark")
                        } else { Text(collection.title) }
                    }
                }
                Button("New collection…", systemImage: "plus", action: onCreateCollection)
            }
            Button("Info", systemImage: "info.circle", action: onOpen)
        }
    }
}

struct LibraryFilterChip<Content: View>: View {
    let title: String
    let label: String
    var enabled = true
    let menu: () -> Content

    init(title: String, label: String, enabled: Bool = true, @ViewBuilder menu: @escaping () -> Content) {
        self.title = title
        self.label = label
        self.enabled = enabled
        self.menu = menu
    }

    var body: some View {
        Menu { menu() } label: {
            HStack(spacing: 7) {
                Text(label).font(FFont.body.weight(.semibold)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(enabled ? Theme.ink2 : Theme.ink3)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .fGlass(Capsule(), interactive: true)
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!enabled)
        .accessibilityLabel(title)
        .accessibilityValue(label)
        .help(title)
    }
}
