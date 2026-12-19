import SwiftUI

// MARK: - Details section building blocks
//
// Plain SwiftUI rails reused by the stacked and tabbed detail layouts. Each
// section hides itself when it has no content; the caller decides ordering.

struct MetaSectionHeader: View {
    let title: String
    var count: Int? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        RowHeader(title: title, note: count.flatMap { $0 > 0 ? "\($0)" : nil }, action: action)
    }
}

/// A horizontal run of cards on a title's page. It bleeds past the page's
/// trailing margin, leaves room for a raised card, and keeps the focused card in
/// view for arrow keys.
struct DetailRail<ID: Hashable, Content: View>: View {
    let ids: [ID]
    var spacing: CGFloat = 18
    /// Short rows lay out every card, so the row is as tall as its longest name.
    var isLazy = true
    let focus: FocusState<ID?>.Binding
    @ViewBuilder var content: () -> Content
    @Environment(\.detailTrailing) private var trailing
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var more = false
    @State private var less = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                Group {
                    if isLazy { LazyHStack(alignment: .top, spacing: spacing) { content() } }
                    else { HStack(alignment: .top, spacing: spacing) { content() } }
                }
                    .padding(.leading, HeroMetrics.leading)
                    .padding(.trailing, trailing)
                    .padding(.vertical, 18)
            }
            .padding(.vertical, -10)
            .onScrollGeometryChange(for: [Bool].self) { geometry in
                [geometry.contentOffset.x > 1,
                 geometry.contentOffset.x + geometry.containerSize.width < geometry.contentSize.width - 1]
            } action: { _, edges in less = edges[0]; more = edges[1] }
            .mask {
                HStack(spacing: 0) {
                    LinearGradient(colors: [less ? .clear : .black, .black], startPoint: .leading, endPoint: .trailing)
                        .frame(width: HeroMetrics.leading)
                    Color.black
                    LinearGradient(colors: [.black, more ? .clear : .black], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 48)
                }
            }
            .padding(.leading, -HeroMetrics.leading)
            .padding(.trailing, -trailing)
            .onMoveCommand { direction in
                guard direction == .left || direction == .right,
                      let current = focus.wrappedValue, let index = ids.firstIndex(of: current) else { return }
                focus.wrappedValue = ids[min(ids.count - 1, max(0, index + (direction == .right ? 1 : -1)))]
            }
            .onChange(of: focus.wrappedValue) { _, value in
                guard let value else { return }
                withAnimation(reduceMotion ? nil : Motion.sheet) { proxy.scrollTo(value, anchor: .center) }
            }
        }
    }
}

private struct DetailTrailingKey: EnvironmentKey { static let defaultValue: CGFloat = 48 }

extension EnvironmentValues {
    var detailTrailing: CGFloat {
        get { self[DetailTrailingKey.self] }
        set { self[DetailTrailingKey.self] = newValue }
    }
}

struct MetaPosterRail: View {
    let title: String
    let items: [MediaItem]
    var onOpen: ((MediaItem) -> Void)?
    var onSeeAll: (() -> Void)? = nil
    var usesBackdrops = false
    var onPlay: ((MediaItem) -> Void)? = nil
    @FocusState private var focusedItem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MetaSectionHeader(title: title, count: items.count, action: onSeeAll)
            DetailRail(ids: items.map(\.id), focus: $focusedItem) {
                ForEach(items) { item in
                    if usesBackdrops {
                        DetailBackdropCard(item: item, onOpen: onOpen, onPlay: onPlay,
                                           isFocused: focusedItem == item.id)
                            .focused($focusedItem, equals: item.id)
                            .id(item.id)
                    } else {
                        HomePosterCard(item: item, width: 148, onOpenDetails: onOpen,
                                       rowFocus: $focusedItem, focusID: item.id)
                            .id(item.id)
                    }
                }
            }
        }
    }
}

struct MetaCastRail: View {
    let cast: [MetaCastMember]
    var onSelect: ((Int) -> Void)?
    var showTitle = true
    @FocusState private var focusedPerson: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showTitle { MetaSectionHeader(title: "Cast", count: cast.count) }
            DetailRail(ids: cast.map(\.id), isLazy: false, focus: $focusedPerson) {
                ForEach(cast) { member in
                    DetailCastCard(member: member, onSelect: onSelect,
                                   isFocused: focusedPerson == member.id)
                        .focused($focusedPerson, equals: member.id)
                        .id(member.id)
                }
            }
        }
    }
}

/// The whole cast on the Cast & crew tab: a wall, not another strip.
struct MetaCastWall: View {
    let cast: [MetaCastMember]
    let onSelect: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            MetaSectionHeader(title: "Cast", count: cast.count)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: DetailCastCard.width, maximum: DetailCastCard.width + 24), spacing: 20)],
                      alignment: .leading, spacing: 28) {
                ForEach(cast) { DetailCastCard(member: $0, onSelect: onSelect) }
            }
        }
    }
}

struct DetailCastCard: View {
    static let width: CGFloat = 124

    let member: MetaCastMember
    let onSelect: ((Int) -> Void)?
    var isFocused = false
    @State private var hovered = false
    @Environment(\.isFocused) private var environmentFocus

    var body: some View {
        Button { onSelect?(member.id) } label: {
            VStack(spacing: 10) {
                CachedImage(
                    url: member.profileURL, contentMode: .fill,
                    targetSize: CGSize(width: 108, height: 108),
                    focus: UnitPoint(x: 0.5, y: 0.2),
                    placeholder: { Theme.raised },
                    failure: { initials }
                )
                .frame(width: 108, height: 108)
                .clipShape(Circle())
                .artLift(Circle(), hovering: hovered, focused: isFocused, surface: .cast)
                VStack(spacing: 2) {
                    // Names wrap; they are never cut to an ellipsis.
                    Text(member.name)
                        .jbs(13, .semibold)
                        .foregroundStyle(Theme.ink)
                        .lineLimit(3)
                    if let character = member.character, !character.isEmpty {
                        Text(character)
                            .jbs(12)
                            .foregroundStyle(Theme.ink2)
                            .lineLimit(2)
                    }
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: Self.width, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovered = $0 }
        .help([member.name, member.character].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityLabel([member.name, member.character].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
    }

    private var initials: some View {
        let letters = member.name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
        return LinearGradient(colors: [Theme.ink.opacity(0.16), Theme.ink.opacity(0.06)], startPoint: .top, endPoint: .bottom)
            .overlay { Text(letters).jbs(30, .semibold).foregroundStyle(Theme.ink.opacity(0.5)) }
    }
}

/// The official trailer leads at full size; teasers, clips and featurettes sit
/// beside it in two compact lines.
struct MetaTrailerRail: View {
    let trailers: [MetaTrailer]
    var onPlay: ((MetaTrailer) -> Void)?
    @FocusState private var focused: String?

    private var ranked: [MetaTrailer] { MetaTrailer.ranked(trailers) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MetaSectionHeader(title: ranked.count == 1 ? "Trailer" : "Trailers & clips",
                              count: ranked.count == 1 ? nil : ranked.count)
            DetailRail(ids: ranked.map(\.id), spacing: 24, isLazy: false, focus: $focused) {
                if let lead = ranked.first {
                    TrailerCard(trailer: lead, isLead: true, isFocused: focused == lead.id) { onPlay?(lead) }
                        .focused($focused, equals: lead.id)
                        .id(lead.id)
                }
                let rest = Array(ranked.dropFirst())
                ForEach(Array(stride(from: 0, to: rest.count, by: 2)), id: \.self) { start in
                    VStack(alignment: .leading, spacing: 20) {
                        ForEach(rest[start..<min(start + 2, rest.count)]) { trailer in
                            TrailerCard(trailer: trailer, isLead: false, isFocused: focused == trailer.id) { onPlay?(trailer) }
                                .focused($focused, equals: trailer.id)
                                .id(trailer.id)
                        }
                    }
                }
            }
        }
    }
}

private struct TrailerCard: View {
    let trailer: MetaTrailer
    let isLead: Bool
    let isFocused: Bool
    let action: () -> Void
    @State private var hovering = false
    @State private var useFallback = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var size: CGSize { isLead ? CGSize(width: 420, height: 236) : CGSize(width: 192, height: 108) }
    private var thumbnail: URL? {
        URL(string: "https://img.youtube.com/vi/\(trailer.key)/\(isLead && !useFallback ? "maxresdefault" : "hqdefault").jpg")
    }

    var body: some View {
        Button(action: action) {
            if isLead {
                // The name sits below: trailer stills carry their own lettering.
                VStack(alignment: .leading, spacing: 10) {
                    art
                        .overlay(alignment: .bottomTrailing) { ArtPlayMark(size: 46).padding(16) }
                        .artCard(14, hovering: hovering, focused: isFocused, surface: .trailers)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(trailer.name).jbs(15, .semibold).foregroundStyle(Theme.ink).lineLimit(1)
                        Text(trailer.category).jbs(13).foregroundStyle(Theme.ink2)
                    }
                }
                .frame(width: size.width, alignment: .leading)
                .contentShape(Rectangle())
            } else {
                HStack(spacing: 14) {
                    art
                        .overlay {
                            if hovering || isFocused {
                                ArtPlayMark(size: 36).transition(reduceMotion ? .opacity : .scale(scale: 0.8).combined(with: .opacity))
                            }
                        }
                        .artCard(hovering: hovering, focused: isFocused, surface: .trailers)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(trailer.name).jbs(13, .semibold).foregroundStyle(Theme.ink).lineLimit(3)
                        Text(trailer.category).jbs(12).foregroundStyle(Theme.ink2)
                    }
                    .multilineTextAlignment(.leading)
                    .frame(width: 150, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .fMotion(Motion.lift, value: hovering || isFocused)
        .accessibilityLabel("Play \(trailer.category.lowercased()): \(trailer.name)")
    }

    private var art: some View {
        CachedImage(url: thumbnail, contentMode: .fill, targetSize: CGSize(width: size.width, height: size.width * 0.75),
                    placeholder: { Theme.raised },
                    failure: { Theme.raised.onAppear { useFallback = true } })
            // hqdefault is 4:3 with black bars baked in; filling crops them off.
            .frame(width: size.width, height: size.height)
            .clipped()
    }
}

private struct DetailBackdropCard: View {
    static let width: CGFloat = 256

    let item: MediaItem
    let onOpen: ((MediaItem) -> Void)?
    let onPlay: ((MediaItem) -> Void)?
    let isFocused: Bool
    @State private var hovering = false
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var library = LibraryStore.shared

    private var facts: String {
        [item.year.map(String.init), item.rating.flatMap { $0 > 0 ? String(format: "★ %.1f", $0) : nil }]
            .compactMap { $0 }.joined(separator: "  ")
    }

    var body: some View {
        Button { onOpen?(item) } label: {
            VStack(alignment: .leading, spacing: 10) {
                art
                    .customPoster(for: item, on: .details, shape: .landscape, size: CGSize(width: Self.width, height: Self.width * 9 / 16))
                    .frame(width: Self.width, height: Self.width * 9 / 16)
                    .artCard(12, hovering: hovering, focused: isFocused, surface: .posters)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).jbs(14, .semibold).foregroundStyle(Theme.ink).lineLimit(1)
                    if !facts.isEmpty {
                        Text(facts).jbs(12).foregroundStyle(Theme.ink2).monospacedDigit()
                    }
                }
                .multilineTextAlignment(.leading)
            }
            .frame(width: Self.width, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .help(item.name)
        .accessibilityLabel(item.name)
        .contextMenu {
            Button("Play") { (onPlay ?? onOpen)?(item) }
            Button(history.entry(itemID: item.id)?.watched == true ? "Mark unwatched" : "Mark watched") {
                history.setWatched(history.entry(itemID: item.id)?.watched != true,
                                   itemID: item.id, mediaType: item.type, title: item.name, poster: item.poster)
            }
            Button(library.isSaved(id: item.id, type: item.type.rawValue) ? "Remove from library" : "Add to library") {
                library.toggle(item)
            }
            Button("Info") { onOpen?(item) }
        }
    }

    @ViewBuilder
    private var art: some View {
        let height = Self.width * 9 / 16
        if let background = item.background.flatMap(URL.init(string:)) {
            CachedImage(url: background, contentMode: .fill, targetSize: CGSize(width: Self.width, height: height),
                        placeholder: { Theme.raised }, failure: { Theme.raised })
        } else if let poster = item.poster.flatMap(URL.init(string:)) {
            PosterSpread(url: poster, width: Self.width, height: height)
        } else {
            LinearGradient(colors: [Theme.ink.opacity(0.2), Theme.ink.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

struct MetaCrewList: View {
    let crew: [MetaCrewMember]
    let onSelect: (Int) -> Void

    /// One entry per person, with every job they hold.
    private var people: [(id: Int, name: String, jobs: String)] {
        var order: [Int] = []
        var rows: [Int: (String, [String])] = [:]
        for member in crew {
            if rows[member.id] == nil { order.append(member.id); rows[member.id] = (member.name, []) }
            if rows[member.id]?.1.contains(member.job) == false { rows[member.id]?.1.append(member.job) }
        }
        return order.compactMap { id in rows[id].map { (id, $0.0, $0.1.joined(separator: ", ")) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MetaSectionHeader(title: "Crew")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 280), spacing: 20)],
                      alignment: .leading, spacing: 6) {
                ForEach(people, id: \.id) { person in
                    CrewRow(name: person.name, jobs: person.jobs) { onSelect(person.id) }
                }
            }
            .padding(.leading, -12)
        }
    }
}

private struct CrewRow: View {
    let name: String
    let jobs: String
    let action: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).jbs(14, .semibold).foregroundStyle(Theme.ink).lineLimit(2)
                Text(jobs).jbs(12).foregroundStyle(Theme.ink2).lineLimit(2)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(QuietRowStyle(focused: focused))
        .focused($focused)
        .focusEffectDisabled()
        .accessibilityLabel("\(name), \(jobs)")
    }
}
