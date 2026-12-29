import SwiftUI

struct LibraryPosterCard: View {
    let item: MediaItem
    var width: CGFloat? = nil
    var posterSurface: CustomPosterSurface = .library
    var isWatched = false
    var isSaved = true
    let status: String
    var collections: [UserCollection] = []
    let posters: PosterCustomization
    let profile: UUID?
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
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @State private var hovered = false

    private var key: String { "\(item.type.rawValue):\(item.id)" }
    private var focused: Bool { focus.wrappedValue == key }
    var body: some View {
        if let desktopScale { desktopCard(scale: desktopScale) }
        else { legacyCard }
    }

    private var legacyCard: some View {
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

    private func desktopCard(scale: CGFloat) -> some View {
        let metrics = NuvioPosterMetrics(style: posters, scale: scale)
        let cardWidth = width ?? metrics.size.width
        let target = CGSize(width: cardWidth, height: cardWidth * metrics.size.height / metrics.size.width)
        let shape = RoundedRectangle(cornerRadius: posters.shape == .circle ? cardWidth / 2 : metrics.radius,
                                     style: .circular)
        let labeled = posters.labels == .always || (posters.labels == .hover && (hovered || focused))
        return VStack(alignment: .leading, spacing: 6 * scale) {
            Button(action: onOpen) {
                desktopImage(target, scale: scale)
                    .posterPreview(item: item, hovered: hovered && screenIsActive,
                                   preferences: posters.previews, profile: profile, onOpen: onOpen,
                                   onWatched: onToggleWatched, onLibrary: onToggleLibrary)
                    .overlay(alignment: .topTrailing) {
                        if isWatched {
                            Image(systemName: "checkmark").font(.system(size: 10 * scale, weight: .bold))
                                .foregroundStyle(Theme.palette.onSecondary)
                                .frame(width: 20 * scale, height: 20 * scale)
                                .background(Theme.accentFill, in: Circle()).padding(6 * scale)
                        }
                    }
                    .frame(width: target.width, height: target.height)
                    .clipShape(shape).contentShape(shape)
            }
            .buttonStyle(.plain).focused(focus, equals: key).focusEffectDisabled()
            .onMoveCommand(perform: onMove)
            .onKeyPress(keys: [.return], phases: [.down]) { event in
                if event.modifiers.contains(.command) { onPlay() } else { onOpen() }
                return .handled
            }
            .onKeyPress(.space) { onToggleWatched(); return .handled }
            .nuvioSecondary(hovered: hovered, focused: focused, radius: metrics.radius) {
                NuvioPosterOptions(title: item.name, subtitle: homeFormatRelease(item.releaseInfo, year: item.year)
                        ?? libraryDisplayTitle(item.type.rawValue),
                    image: posters.shape == .landscape ? item.background ?? item.poster : item.poster ?? item.background,
                    marker: isWatched ? .watched : nil,
                    actions: [.library(isSaved, perform: onToggleLibrary), .watched(isWatched, perform: onToggleWatched)])
            }
            .accessibilityLabel("\(item.name), \(status)")
            .accessibilityAction(named: Text("Play"), onPlay)
            .accessibilityAction(named: Text(isWatched ? "Mark unwatched" : "Mark watched"), onToggleWatched)
            .accessibilityAction(named: Text(isSaved ? "Remove from library" : "Add to library"), onToggleLibrary)
            .accessibilityAction(named: Text("New collection"), onCreateCollection)
            .help("\(item.name) · \(status)")
            .artLift(shape, hovering: hovered, focused: focused, surface: .posters)
            if metrics.labels {
                Text(item.name).font(NuvioDesktop.font(14 * scale)).foregroundStyle(Theme.ink)
                    .lineLimit(1).opacity(labeled ? 1 : 0).accessibilityHidden(true)
                if metrics.detail {
                    Text(homeFormatRelease(item.releaseInfo, year: item.year) ?? "")
                        .font(NuvioDesktop.font(12 * scale)).foregroundStyle(Theme.ink3)
                        .lineLimit(1).opacity(labeled ? 1 : 0).accessibilityHidden(true)
                }
            }
        }
        .frame(width: cardWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu { menu }
        .onHomeHover { inside in if hovered != inside { hovered = inside } }
        .onChange(of: screenIsActive) { _, active in if !active && hovered { hovered = false } }
    }

    private func desktopImage(_ size: CGSize, scale: CGFloat) -> some View {
        let landscape = posters.shape == .landscape
        let source = landscape ? item.background ?? item.poster : item.poster ?? item.background
        let fallback = source.flatMap(URL.init(string:))
        let overlay = landscape && (posters.alwaysShowLandscapeClearlogo || posters.templateRevision == nil)
        return Group {
            if posters.artSource == .pictorium {
                PictoriumPosterArt(item: item, fallbackURL: fallback, targetSize: size,
                                   instance: posters.pictoriumInstance, language: EnrichmentStore.shared.settings.tmdbLanguage)
            } else {
                CachedImage(url: fallback, targetSize: size) {
                    Theme.surface
                } failure: {
                    Theme.raised.overlay(alignment: .bottomLeading) {
                        Text(item.name).font(NuvioDesktop.font(15 * scale, .semibold))
                            .foregroundStyle(Theme.ink).lineLimit(3).padding(12 * scale)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay(alignment: .bottomLeading) {
            if overlay {
                ZStack(alignment: .bottomLeading) {
                    LinearGradient(colors: [.clear, .black.opacity(0.76)], startPoint: .top, endPoint: .bottom)
                        .frame(height: size.height * 0.52)
                    if let logo = item.logo?.trimmingCharacters(in: .whitespaces), !logo.isEmpty {
                        TitleLogo(title: item.name, logo: logo, box: CGSize(width: min(128 * scale, size.width * 0.64),
                            height: 34 * scale), titleSize: 13 * scale, alignment: .leading).padding(10 * scale)
                    } else if posters.labels != .never {
                        Text(item.name).font(NuvioDesktop.font(13 * scale, .semibold)).foregroundStyle(Theme.ink)
                            .lineLimit(1).padding(10 * scale)
                    }
                }
            }
        }
        .modifier(NuvioLibraryTemplate(enabled: posters.templateRevision != nil && !(landscape && posters.alwaysShowLandscapeClearlogo),
            item: item, surface: posterSurface, shape: posters.shape, size: size))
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
            .posterPreview(item: item, hovered: hovered && screenIsActive, preferences: posters.previews, profile: profile)
            .clipShape(RoundedRectangle(cornerRadius: Radius.artwork))
    }

    @ViewBuilder private var posterImage: some View {
        let fallbackURL = (item.poster ?? item.background).flatMap(URL.init(string:))
        let targetSize = CGSize(width: width ?? 176, height: (width ?? 176) * 1.5)
        if posters.artSource == .pictorium {
            PictoriumPosterArt(item: item, fallbackURL: fallbackURL, targetSize: targetSize,
                               instance: posters.pictoriumInstance,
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

private struct NuvioLibraryTemplate: ViewModifier {
    let enabled: Bool
    let item: MediaItem
    let surface: CustomPosterSurface
    let shape: PosterShape
    let size: CGSize

    func body(content: Content) -> some View {
        if enabled { content.customPoster(for: item, on: surface, shape: shape, size: size) }
        else { content }
    }
}

struct LibraryFilterChip<Content: View>: View {
    @Environment(\.nuvioDesktopScale) private var desktopScale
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
        if let desktopScale {
            Menu { menu() } label: {
                HStack(spacing: 8 * desktopScale) {
                    Text(label).font(NuvioDesktop.font(14 * desktopScale, .semibold)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 10 * desktopScale, weight: .medium))
                }
                .foregroundStyle(enabled ? Theme.ink : Theme.ink3)
                .padding(.horizontal, 14 * desktopScale)
                .frame(height: 40 * desktopScale)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12 * desktopScale))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .fixedSize().disabled(!enabled)
            .accessibilityLabel(title).accessibilityValue(label).help(title)
        } else { legacyMenu }
    }

    private var legacyMenu: some View {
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
