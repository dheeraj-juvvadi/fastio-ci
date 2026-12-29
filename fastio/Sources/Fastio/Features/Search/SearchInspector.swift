import SwiftUI

struct SearchInspector: View {
    let state: SearchTitleState
    let person: SearchPerson?
    let play: () -> Void
    let open: () -> Void
    let openPerson: () -> Void
    @Environment(\.artworkPhase) private var artwork
    @State private var backdropFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let person {
                HStack(spacing: 16) {
                    SearchPortrait(person: person, size: 68)
                    title(person.name)
                }
                .padding(20)
            } else if state.item.background != nil && !backdropFailed {
                art
            } else {
                compactTitle
            }
            VStack(alignment: .leading, spacing: 16) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                    if let person {
                        fact("Title", state.item.name)
                        fact("Role", person.role)
                    } else {
                        properties
                    }
                }
                .font(FFont.body)
                .monospacedDigit()
                actions
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 22)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: Radius.panel))
        .overlay(RoundedRectangle(cornerRadius: Radius.panel).strokeBorder(Theme.fill2, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .onChange(of: state.item.background) { _, _ in backdropFailed = false }
    }

    /// A missing backdrop is a compact portrait header, never a large blank
    /// rectangle. The poster may already be resident from the selected row.
    private var compactTitle: some View {
        HStack(spacing: 16) {
            if artwork != .released, let poster = state.item.poster.flatMap(URL.init(string:)) {
                let size = CGSize(width: 64, height: 96)
                Theme.raised
                    .frame(width: size.width, height: size.height)
                    .overlay {
                        CachedImage(url: poster, targetSize: size, placeholder: { Theme.raised }, failure: { monogram })
                            .customPoster(for: state.item, on: .search, size: size)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .accessibilityHidden(true)
            }
            title(state.item.name)
        }
        .padding(20)
    }

    private var monogram: some View {
        Text(String(state.item.name.prefix(1))).jbs(22, .semibold).foregroundStyle(Theme.ink2)
    }

    private var art: some View {
        Theme.raised
            .aspectRatio(16.0 / 9, contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    if artwork != .released {
                        CachedImage(url: state.item.background.flatMap(URL.init(string:)),
                                    targetSize: geometry.size, focus: UnitPoint(x: 0.5, y: 0.32),
                                    placeholder: { Theme.raised }, failure: {
                            Theme.raised.onAppear { backdropFailed = true }
                        })
                            .customPoster(for: state.item, on: .search, shape: .landscape, size: geometry.size)
                    }
                }
                .accessibilityHidden(true)
            }
            .clipped()
            .overlay(LinearGradient(stops: [.init(color: .clear, location: 0.33),
                                             .init(color: Theme.surface.opacity(0.86), location: 0.86),
                                             .init(color: Theme.surface, location: 1)],
                                    startPoint: .top, endPoint: .bottom))
            .overlay(alignment: .bottomLeading) {
                title(state.item.name).padding(.horizontal, 20).padding(.bottom, 8)
            }
            .padding(.bottom, 10)
    }

    private func title(_ title: String) -> some View {
        Text(title).jbs(22, .bold).tracking(-0.45).foregroundStyle(Theme.ink)
            .lineLimit(2).minimumScaleFactor(0.84).fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var properties: some View {
        let item = state.item
        let facts = state.facts
        let seasons = facts.seasonCount ?? Set((item.videos ?? []).compactMap(\.season).filter { $0 > 0 }).count
        if SearchFactsLogic.isSeries(item.type) {
            fact("Type", seasons > 0 ? "Series · \(seasons) \(seasons == 1 ? "season" : "seasons")" : "Series")
        } else if item.year == nil {
            fact("Type", item.type == .movie ? "Movie" : discoverTypeLabel(item.type.rawValue))
        }
        fact("Year", item.year.map(String.init))
        if let minutes = facts.runtimeMinutes ?? runtimeMinutes(from: item.runtime) ?? state.progress.runtimeMinutes, minutes > 0 {
            fact("Runtime", formatMinutes(minutes))
        }
        fact("Language", facts.languageCode.map(SearchFactsLogic.languageName))
        fact("Director", facts.director)
        fact("Music", facts.music)
        if facts.director == nil { fact("Genre", item.genres?.prefix(2).joined(separator: ", ")) }
        if let rating = item.rating, rating.isFinite, rating > 0 {
            fact("Rating", String(format: "%.1f / 10", rating))
        }
        if let status = state.status.text {
            let percent = SearchListModel.percent(state.status.fraction)
            fact("Progress", percent == status ? status : joined([percent, status]))
        }
        if state.saved { fact("Library", "Saved") }
    }

    @ViewBuilder private func fact(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            GridRow(alignment: .firstTextBaseline) {
                Text(label).foregroundStyle(Theme.ink2).frame(minWidth: 76, alignment: .leading)
                Text(value).foregroundStyle(Theme.ink).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { buttons }.fixedSize()
            VStack(alignment: .leading, spacing: 8) { buttons }
        }
    }

    @ViewBuilder private var buttons: some View {
        if let person {
            if person.tmdbID != nil {
                PillButton(title: "View credits", height: 38, isOn: true, action: openPerson)
            }
            PillButton(title: "Title details", height: 38, action: open)
        } else {
            PillButton(title: state.action, height: 38, isOn: true,
                       accessibilityTitle: "\(state.action), \(state.item.name)", action: play)
            PillButton(title: "Details", height: 38, accessibilityTitle: "Details for \(state.item.name)", action: open)
        }
    }
}
