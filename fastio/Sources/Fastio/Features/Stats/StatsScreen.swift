import SwiftUI

// MARK: - Viewing stats
//
// One drawing carries the page: each day is a column as tall as the time
// watched, built from the artwork of what was watched. Reading along it is the
// month. Everything below answers a question about a column or a title.

struct StatsScreen: View {
    @ObservedObject private var ledger = ViewingLedger.shared
    @ObservedObject private var history = WatchHistory.shared
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var resume = ResumePlaybackCoordinator.shared
    @State private var period: StatsPeriod
    @State private var selected: String?
    @State private var path = NavigationPath()
    @State private var sourceRequest: StatsSourceRequest?
    @State private var scrollMemory = BrowseScrollMemory()
    @State private var report: (request: ViewingReportRequest, stats: ViewingStats)?
    @State private var skylineGrown = false
    @Environment(\.mountsBrowseContent) private var mountsBrowseContent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let calendar = Calendar.current

    init(period: StatsPeriod = .current(), selected: String? = nil) {
        _period = State(initialValue: period)
        _selected = State(initialValue: selected)
    }

    var body: some View {
        BrowseScrollHost(mounted: mountsBrowseContent, path: path, presenting: sourceRequest != nil) {
            NavigationStack(path: $path) {
                BrowseScrollHost(mounted: mountsBrowseContent) { statsScroll }
                    .background(Theme.canvas)
                    .artContext(false)
                    .navigationDestination(for: MediaItem.self) { AnyView(DetailScreen(item: $0)) }
                    .navigationDestination(for: TasteMode.self) { AnyView(TasteDestination(initial: $0)) }
            }
        }
        .environment(\.pushTitle, PushTitleAction { path.append($0) })
        .onChange(of: period) { _, _ in if selected != nil { selected = nil } }
        .onChange(of: ledger.profileID) { _, _ in
            if report != nil { report = nil }
            scrollMemory.reset()
        }
        .sheet(item: $sourceRequest) { request in
            AnyView(StreamListView(item: settings.home.seriesMetadata[request.entry.itemID] ?? request.entry.mediaItem,
                                   video: request.entry.isEpisode ? Video(id: request.entry.id,
                                       season: request.entry.season, episode: request.entry.episode) : nil,
                                   onClose: { sourceRequest = nil }))
        }
    }

    private var reportRequest: ViewingReportRequest? {
        guard ledger.document != nil else { return nil }
        return ViewingReportRequest(profile: ledger.profileID, revision: ledger.revision,
                                    period: period, day: calendar.startOfDay(for: Date()))
    }

    private var statsScroll: some View {
        let request = reportRequest
        let stats = report?.request == request ? report?.stats : nil
        let unfinished = request == nil || stats != nil ? UnfinishedTitle.list(history.continueWatching) : []
        return GeometryReader { geometry in
            recapScroll(stats, unfinished: unfinished, viewport: StatsViewport(width: geometry.size.width))
        }
        .task(id: request) {
            guard let request else {
                if report != nil { report = nil }
                return
            }
            guard report?.request != request, let document = ledger.document, request == reportRequest,
                  let result = await request.project(document, calendar: calendar),
                  !Task.isCancelled, request == reportRequest else { return }
            report = (request, result)
        }
    }

    private func recapScroll(_ stats: ViewingStats?, unfinished: [UnfinishedTitle], viewport: StatsViewport) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                header(in: viewport)
                if ledger.loadFailed {
                    Text("Your viewing record could not be read. The file was left untouched and nothing is being counted.")
                        .jbs(15).foregroundStyle(Theme.ink2).frame(maxWidth: 520, alignment: .leading)
                } else if let stats {
                    if stats.seconds > 0 { AnyView(recap(stats, in: viewport)) } else { AnyView(empty(stats)) }
                }
                if !unfinished.isEmpty { AnyView(unfinishedSection(unfinished)) }
                if let stats, stats.seconds > 0 {
                    AnyView(titlesSection(stats))
                    if !stats.isSparse { AnyView(hoursSection(stats)) }
                }
            }
            .padding(.leading, HeroMetrics.leading)
            .padding(.trailing, viewport.trailingInset)
            .padding(.top, 56)
            .padding(.bottom, 64)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .restoreBrowseScroll(scrollMemory)
        .scrollClipDisabled()
    }

    // MARK: Header

    private func header(in viewport: StatsViewport) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            periodHeader(in: viewport)
            if !viewport.inlineTasteLinks { tasteLinks }
        }
    }

    private var tasteLinks: some View {
        HStack(spacing: 8) {
            PillButton(title: "Your taste", height: 36) { path.append(TasteMode.overview) }
            PillButton(title: "Fastio Wrapped", height: 36) { path.append(TasteMode.wrapped) }
        }
    }

    private func periodHeader(in viewport: StatsViewport) -> some View {
        HStack(alignment: .center, spacing: 16) {
            Text(period.title(calendar))
                .jbs(34, .bold).tracking(-0.9)
                .foregroundStyle(Theme.ink)
                .contentTransition(.numericText())
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 6) {
                Droplet(icon: "chevron.left", size: 32, accessibilityTitle: "Previous \(noun)") { move(-1) }
                    .disabled(!canGoBack)
                Droplet(icon: "chevron.right", size: 32, accessibilityTitle: "Next \(noun)") { move(1) }
                    .disabled(period.interval(calendar).end > Date())
            }
            Spacer(minLength: 16)
            if viewport.inlineTasteLinks { tasteLinks }
            TextTabs(items: [(false, "Month"), (true, "Year")], selection: Binding(
                get: { if case .year = period { true } else { false } },
                set: { yearly in
                    let now = StatsPeriod.current()
                    period = yearly ? .year(period.year)
                        : (period.year == now.year ? now : .month(year: period.year, month: 12))
                }))
        }
        .animation(reduceMotion ? nil : Motion.sheet, value: period)
    }

    private var noun: String { if case .year = period { "year" } else { "month" } }
    private var canGoBack: Bool {
        guard let since = ledger.document?.since else { return false }
        return period.interval(calendar).start > since
    }
    private func move(_ by: Int) { period = period.offset(by) }

    // MARK: Recap

    private func recap(_ stats: ViewingStats, in viewport: StatsViewport) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(alignment: .lastTextBaseline, spacing: 40) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(ViewingStats.duration(stats.seconds))
                        .jbs(viewport.totalSize, .bold).tracking(-3)
                        .monospacedDigit()
                        .foregroundStyle(Theme.ink)
                        .contentTransition(.numericText())
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text(coverageNote(stats)).jbs(13).foregroundStyle(Theme.ink2)
                }
                Spacer(minLength: 0)
                fact(ViewingStats.duration(stats.movieSeconds), "Movies", stats.finishedMovies, "finished")
                fact(ViewingStats.duration(stats.episodeSeconds), "Episodes", stats.finishedEpisodes, "finished")
                fact("\(stats.activeDays)", stats.activeDays == 1 ? "Day watched" : "Days watched", nil, "")
            }
            .accessibilityElement(children: .combine)

            ArtSkyline(stats: stats, selected: $selected, grown: $skylineGrown)
            drilldown(stats)
        }
    }

    private func fact(_ value: String, _ label: String, _ count: Int?, _ unit: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).jbs(22, .semibold).monospacedDigit().foregroundStyle(Theme.ink).fixedSize()
            Text(count.map { $0 > 0 ? "\(label), \($0) \(unit)" : label } ?? label)
                .jbs(13).foregroundStyle(Theme.ink2).fixedSize()
        }
    }

    private func coverageNote(_ stats: ViewingStats) -> String {
        switch stats.coverage {
        case .full: return "Played on this Mac"
        case .partial(let since), .none(let since):
            return "Played on this Mac since \(since.formatted(.dateTime.day().month(.wide)))"
        }
    }

    @ViewBuilder
    private func drilldown(_ stats: ViewingStats) -> some View {
        if let column = stats.columns.first(where: { $0.id == selected }) {
            VStack(alignment: .leading, spacing: 10) {
                RowHeader(title: columnTitle(column), note: ViewingStats.duration(column.seconds))
                ForEach(column.titles) { title in
                    StatsTitleRow(title: title, total: column.titles.first?.seconds ?? 1) { open(title) }
                }
            }
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -8)))
            .id(column.id)
        }
    }

    private func columnTitle(_ column: ViewingStats.Column) -> String {
        if case .year = period { return column.start.formatted(.dateTime.month(.wide)) }
        return column.start.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }

    // MARK: Empty

    private func empty(_ stats: ViewingStats) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            switch stats.coverage {
            case .none(let since):
                Text("Not counted").jbs(28, .bold).tracking(-0.6).foregroundStyle(Theme.ink)
                Text("Viewing time on this Mac is counted from \(since.formatted(.dateTime.day().month(.wide).year())).")
                    .jbs(15).foregroundStyle(Theme.ink2)
            case .partial(let since):
                Text("Nothing played yet").jbs(28, .bold).tracking(-0.6).foregroundStyle(Theme.ink)
                Text("Counting began \(since.formatted(.dateTime.day().month(.wide))). Your watch history keeps positions, not time, so earlier viewing can't be added up.")
                    .jbs(15).lineSpacing(4).foregroundStyle(Theme.ink2)
            case .full:
                Text("Nothing played").jbs(28, .bold).tracking(-0.6).foregroundStyle(Theme.ink)
                Text("No playback on this Mac in \(period.title(calendar)).").jbs(15).foregroundStyle(Theme.ink2)
            }
        }
        .frame(maxWidth: 520, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Unfinished

    private func unfinishedSection(_ unfinished: [UnfinishedTitle]) -> some View {
        let movies = unfinished.filter { !$0.entry.isEpisode }
        let episodes = unfinished.filter { $0.entry.isEpisode }
        let left = unfinished.compactMap(\.minutesLeft).reduce(0, +)
        return VStack(alignment: .leading, spacing: 12) {
            RowHeader(title: "Unfinished", note: [
                movies.isEmpty ? nil : "\(movies.count) \(movies.count == 1 ? "movie" : "movies")",
                episodes.isEmpty ? nil : "\(episodes.count) \(episodes.count == 1 ? "episode" : "episodes")",
                left > 0 ? "about \(formatMinutes(left)) left" : nil
            ].compactMap { $0 }.joined(separator: ", "))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 460, maximum: 680), spacing: 20)], alignment: .leading, spacing: 8) {
                ForEach(unfinished.prefix(8)) { row in
                    UnfinishedRow(row: row, starting: resume.startingKey == row.id,
                                  onOpen: { path.append(item(for: row.entry)) }, onResume: { play(row.entry) })
                }
            }
            .padding(.leading, -10)
            if let message = resume.errorMessage {
                Text(message).jbs(13).foregroundStyle(Theme.ink2)
            }
        }
    }

    private func item(for entry: WatchHistoryEntry) -> MediaItem {
        var item = settings.home.seriesMetadata[entry.itemID] ?? entry.mediaItem
        item.background = item.background ?? entry.background
        return item
    }

    private func play(_ entry: WatchHistoryEntry) {
        resume.play(entry, startOver: false, item: item(for: entry)) { sourceRequest = StatsSourceRequest(entry: entry) }
    }

    // MARK: Titles and hours

    private func titlesSection(_ stats: ViewingStats) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            RowHeader(title: "Titles", note: "\(stats.titles.count)")
            ForEach(stats.titles.prefix(12)) { title in
                StatsTitleRow(title: title, total: stats.titles.first?.seconds ?? 1) { open(title) }
            }
        }
    }

    private func hoursSection(_ stats: ViewingStats) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            RowHeader(title: "Time of day")
            HoursStrip(hours: stats.hours)
        }
    }

    private func open(_ title: ViewingStats.Title) {
        if let known = settings.home.seriesMetadata[title.id] { path.append(known); return }
        path.append(MediaItem(id: title.id, type: MediaType(rawValue: title.mediaType) ?? .movie,
                              name: title.name, poster: title.poster))
    }
}

struct StatsViewport: Equatable {
    let inlineTasteLinks: Bool
    let totalSize: CGFloat
    let trailingInset: CGFloat

    init(width: CGFloat) {
        inlineTasteLinks = width >= 960
        totalSize = width < 1000 ? 72 : 96
        trailingInset = width + 76 < 1280 ? 32 : 48
    }
}

private struct StatsSourceRequest: Identifiable {
    let entry: WatchHistoryEntry
    var id: String { entry.id }
}

// MARK: - Skyline

/// Columns of artwork. Height is time; each title's share of a column is its
/// share of that day.
private struct ArtSkyline: View {
    let stats: ViewingStats
    @Binding var selected: String?
    @Binding var grown: Bool
    @FocusState private var focused: Bool
    @State private var hovered: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let height: CGFloat = 260
    private var peak: Double { max(stats.busiest?.seconds ?? 1, 1) }
    private var shownID: String? { hovered ?? selected }
    private var playable: [ViewingStats.Column] { stats.columns.filter { $0.seconds > 0 } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: stats.columns.count > 12 ? 4 : 14) {
                ForEach(Array(stats.columns.enumerated()), id: \.element.id) { index, column in
                    columnView(column, index: index)
                }
            }
            .frame(height: height + 26, alignment: .bottom)
            .overlay(alignment: .topLeading) { scale }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            guard direction == .left || direction == .right, !playable.isEmpty else { return }
            let current = playable.firstIndex { $0.id == selected }
            let next = direction == .right ? (current ?? -1) + 1 : (current ?? playable.count) - 1
            selected = playable[min(playable.count - 1, max(0, next))].id
        }
        .onExitCommand { selected = nil }
        .fFocusRing(RoundedRectangle(cornerRadius: 12), isFocused: focused)
        .onAppear { grown = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Viewing time by \(stats.columns.count > 12 ? "day" : "month")")
    }

    /// One true line: the tallest column's time.
    private var scale: some View {
        HStack(spacing: 8) {
            Text(ViewingStats.duration(peak)).jbs(12).monospacedDigit().foregroundStyle(Theme.ink2)
            Rectangle().fill(Theme.ink.opacity(0.12)).frame(height: 1)
        }
        .offset(y: -14)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func columnView(_ column: ViewingStats.Column, index: Int) -> some View {
        let tall = max(column.seconds > 0 ? 6 : 0, height * CGFloat(column.seconds / peak))
        let isShown = shownID == column.id
        let dim = shownID != nil && !isShown
        return Button {
            selected = selected == column.id ? nil : column.id
        } label: {
            VStack(spacing: 8) {
                Spacer(minLength: 0)
                if column.seconds > 0 {
                    ArtColumn(column: column, height: tall)
                        .frame(height: grown || reduceMotion ? tall : 6, alignment: .bottom)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(Theme.ink.opacity(isShown ? 0.9 : 0.1), lineWidth: isShown ? 2 : 1)
                        }
                        .opacity(dim ? 0.45 : 1)
                        .animation(reduceMotion ? nil : Motion.lift.delay(Double(index) * 0.012), value: grown)
                } else {
                    Capsule().fill(Theme.ink.opacity(column.isFuture || column.isUncounted ? 0.05 : 0.16))
                        .frame(height: 3)
                }
                Text(column.label)
                    .jbs(11, isShown ? .semibold : .regular).monospacedDigit()
                    .foregroundStyle(isShown ? Theme.ink : Theme.ink2.opacity(column.isFuture || column.isUncounted ? 0.4 : 1))
                    .frame(height: 14)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(column.seconds <= 0)
        .onHover { inside in
            guard column.seconds > 0 else { return }
            if inside { hovered = column.id } else if hovered == column.id { hovered = nil }
        }
        .fMotion(Motion.snap, value: shownID)
        .help(column.seconds > 0 ? "\(column.start.formatted(.dateTime.day().month(.wide))): \(ViewingStats.duration(column.seconds))" : "")
        .accessibilityLabel(column.start.formatted(.dateTime.day().month(.wide)))
        .accessibilityValue(column.isUncounted ? "Not counted" : ViewingStats.duration(column.seconds))
        .accessibilityAddTraits(selected == column.id ? .isSelected : [])
    }
}

private struct ArtColumn: View {
    let column: ViewingStats.Column
    let height: CGFloat

    var body: some View {
        // Four pictures at most; the rest share one plain band, true to size.
        let shown = Array(column.titles.prefix(4))
        let total = max(column.seconds, 1)
        let rest = column.titles.dropFirst(4).reduce(0) { $0 + $1.seconds }
        let usable = height - CGFloat(shown.count - 1 + (rest > 0 ? 1 : 0))
        VStack(spacing: 1) {
            ForEach(shown) { title in
                GeometryReader { proxy in
                    CachedImage(url: title.poster.flatMap(URL.init(string:)), contentMode: .fill,
                                targetSize: CGSize(width: 90, height: 135),
                                focus: UnitPoint(x: 0.5, y: 0.25),
                                placeholder: { Theme.raised2 }, failure: { fallback(title) })
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                }
                .frame(height: max(2, usable * CGFloat(title.seconds / total)))
            }
            if rest > 0 {
                Theme.ink.opacity(0.22).frame(height: max(2, usable * CGFloat(rest / total)))
            }
        }
        .frame(height: height, alignment: .bottom)
    }

    private func fallback(_ title: ViewingStats.Title) -> some View {
        // A stable tone per title; never random between launches.
        let tone = title.id.unicodeScalars.reduce(UInt32(0)) { ($0 &* 31) &+ $1.value } % 5
        return Theme.ink.opacity(0.18 + Double(tone) * 0.07)
    }
}

// MARK: - Rows

private struct StatsTitleRow: View {
    let title: ViewingStats.Title
    let total: Double
    let action: () -> Void
    @FocusState private var focused: Bool

    private var detail: String {
        var parts: [String] = []
        if title.episodes > 0 { parts.append("\(title.episodes) \(title.episodes == 1 ? "episode" : "episodes")") }
        else { parts.append(title.mediaType == MediaType.movie.rawValue ? "Movie" : "Series") }
        if title.finished > 0 { parts.append("\(title.finished) finished") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                CachedImage(url: title.poster.flatMap(URL.init(string:)), contentMode: .fill,
                            targetSize: CGSize(width: 40, height: 60),
                            placeholder: { Theme.raised }, failure: { Theme.raised2 })
                    .frame(width: 40, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title.name).jbs(15, .semibold).foregroundStyle(Theme.ink).lineLimit(1)
                    Text(detail).jbs(13).foregroundStyle(Theme.ink2)
                }
                .frame(width: 280, alignment: .leading)
                GeometryReader { proxy in
                    Capsule().fill(Theme.lamp)
                        .frame(width: max(4, proxy.size.width * CGFloat(title.seconds / max(total, 1))), height: 6)
                        .frame(maxHeight: .infinity, alignment: .center)
                }
                .frame(height: 20)
                Text(ViewingStats.duration(title.seconds))
                    .jbs(15, .semibold).monospacedDigit().foregroundStyle(Theme.ink)
                    .frame(width: 90, alignment: .trailing)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(QuietRowStyle(focused: focused))
        .focused($focused)
        .focusEffectDisabled()
        .padding(.horizontal, -10)
        .accessibilityLabel("\(title.name), \(detail), \(ViewingStats.duration(title.seconds))")
    }
}

private struct UnfinishedRow: View {
    let row: UnfinishedTitle
    let starting: Bool
    let onOpen: () -> Void
    let onResume: () -> Void
    @FocusState private var focused: Bool

    private var detail: String {
        [row.entry.season.flatMap { s in row.entry.episode.map { "S\(s) E\($0)" } },
         row.minutesLeft.map { "about \(formatMinutes($0)) left" } ?? "\(row.entry.percent)% watched",
         "played \(row.entry.updatedAt.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))"]
            .compactMap { $0 }.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    art
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.entry.title).jbs(14, .semibold).foregroundStyle(Theme.ink).lineLimit(1)
                        Text(detail).jbs(12).foregroundStyle(Theme.ink2).lineLimit(1)
                        ProgressPill(fraction: row.entry.progress).frame(maxWidth: 160)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .focusEffectDisabled()
            .accessibilityLabel("\(row.entry.title), \(detail)")
            PillButton(title: starting ? "Starting" : "Resume", icon: "play.fill", height: 32,
                       accessibilityTitle: "Resume \(row.entry.title)", action: onResume)
                .disabled(starting)
        }
        .padding(10)
        .background { if focused { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.ink, lineWidth: 2) } }
    }

    @ViewBuilder private var art: some View {
        let source = ContinueWatchingArtwork.sources(for: row.entry).first
        if let source, let url = URL(string: source.url) {
            Group {
                if source.isLandscape {
                    CachedImage(url: url, contentMode: .fill, targetSize: CGSize(width: 112, height: 63),
                                placeholder: { Theme.raised }, failure: { Theme.raised2 })
                } else { PosterSpread(url: url, width: 112, height: 63) }
            }
            .frame(width: 112, height: 63)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 8).fill(Theme.raised2).frame(width: 112, height: 63)
        }
    }
}

/// Midnight to midnight, one bar an hour.
private struct HoursStrip: View {
    let hours: [Double]
    private var peak: Double { max(hours.max() ?? 1, 1) }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            ForEach(hours.indices, id: \.self) { hour in
                VStack(spacing: 6) {
                    Capsule()
                        .fill(hours[hour] > 0 ? Theme.lamp : Theme.ink.opacity(0.12))
                        .frame(height: hours[hour] > 0 ? max(6, 72 * CGFloat(hours[hour] / peak)) : 3)
                    Text(hour % 6 == 0 ? label(hour) : " ").jbs(11).foregroundStyle(Theme.ink2).fixedSize()
                }
                .frame(maxWidth: .infinity)
                .help("\(label(hour)): \(ViewingStats.duration(hours[hour]))")
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label(hour))
                .accessibilityValue(ViewingStats.duration(hours[hour]))
            }
        }
        .frame(height: 100, alignment: .bottom)
    }

    private func label(_ hour: Int) -> String {
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: hour)) ?? Date()
        return date.formatted(.dateTime.hour())
    }
}
