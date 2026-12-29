import Foundation
import Combine

// MARK: - Library display settings + sorting (port of LibraryDisplaySettings.kt)

public enum LibraryLayoutMode: String, Codable, CaseIterable, Sendable {
    case horizontal
    case vertical
}

public enum LibrarySortOption: String, Codable, CaseIterable, Sendable {
    case `default`
    case addedDesc
    case addedAsc
    case releasedDesc
    case releasedAsc
    case titleAsc
    case titleDesc
    case shuffle

    public var label: String {
        switch self {
        case .shuffle: return "Shuffle"
        case .default: return "Default / provider order"
        case .addedDesc: return "Recently added"
        case .addedAsc: return "Oldest added"
        case .releasedDesc: return "Release date (newest)"
        case .releasedAsc: return "Release date (oldest)"
        case .titleAsc: return "Title (A–Z)"
        case .titleDesc: return "Title (Z–A)"
        }
    }
}

// MARK: - Store

public final class LibraryDisplaySettings: ObservableObject {
    public static let shared = LibraryDisplaySettings()

    @Published public private(set) var layoutMode: LibraryLayoutMode = .horizontal
    @Published public private(set) var sortOption: LibrarySortOption = .default

    private let document = ProfileLibraryDocument("library-display", empty: Stored(), key: \.display)
    var currentFile: URL { document.file }
    var isHydrated: Bool { document.isHydrated }
    public static var fileURL: URL {
        get { shared.currentFile }
        set { shared.open(newValue, migrateLegacy: false) }
    }

    struct Stored: Codable, Sendable {
        var layoutMode = LibraryLayoutMode.horizontal.rawValue
        var sortOption = LibrarySortOption.default.rawValue
    }

    func bind(_ batch: ProfileLibraryBootstrap?) {
        document.bind(batch)
        apply(Stored())
    }

    @discardableResult
    func hydrate(_ batch: ProfileLibraryBootstrap? = nil) -> Bool {
        document.hydrate(batch, publish: apply)
    }

    public func syncProfile(_ profileID: UUID?, migrateLegacy: Bool) {
        guard let profileID else { bind(nil); return }
        open(ProfileLibraryStorage.file("library-display", profileID: profileID), migrateLegacy: migrateLegacy)
    }

    private func open(_ file: URL, migrateLegacy: Bool) {
        document.open(file, migrateLegacy: migrateLegacy, publish: apply)
    }

    private func apply(_ loaded: Stored) {
        let layout = LibraryLayoutMode(rawValue: loaded.layoutMode) ?? .horizontal
        let sort = LibrarySortOption(rawValue: loaded.sortOption) ?? .default
        if layoutMode != layout { layoutMode = layout }
        if sortOption != sort { sortOption = sort }
    }

    public func setLayoutMode(_ mode: LibraryLayoutMode) {
        guard hydrate(), layoutMode != mode else { return }
        layoutMode = mode
        save()
    }

    public func toggleLayoutMode() {
        guard hydrate() else { return }
        setLayoutMode(layoutMode == .horizontal ? .vertical : .horizontal)
    }

    public func setSortOption(_ option: LibrarySortOption) {
        guard hydrate(), sortOption != option else { return }
        sortOption = option
        save()
    }

    private func save() {
        guard isHydrated else { return }
        do {
            try FileManager.default.createDirectory(at: currentFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(Stored(layoutMode: layoutMode.rawValue, sortOption: sortOption.rawValue))
            try data.write(to: currentFile, options: .atomic)
        } catch {
            print("[fastio] library display settings save failed: \(error.localizedDescription)")
        }
    }

}

// MARK: - Sort availability (source `availableLibrarySortOptions` / `effective…`)
//
// fastio's library is the LOCAL source, so unlike the tracking providers it has
// no provider order and no release-order endpoint.

public let releaseSortOptions: Set<LibrarySortOption> = [.releasedDesc, .releasedAsc]

public func availableLibrarySortOptions() -> [LibrarySortOption] {
    LibrarySortOption.allCases
}

public func effectiveLibrarySortOption(_ selected: LibrarySortOption) -> LibrarySortOption {
    selected
}

// MARK: - Sorting (source `sortLibraryItems`)

private let leadingTitleArticle = try? NSRegularExpression(pattern: "^(the|an|a)\\s+", options: [.caseInsensitive])
private let releaseYearRegex = try? NSRegularExpression(pattern: "\\d{4}")

private func libraryTitleTieBreak(_ item: LibraryItem) -> String {
    item.name.isEmpty ? item.id.lowercased() : item.name.lowercased()
}

private func libraryTitleSortKey(_ item: LibraryItem) -> String {
    var key = libraryTitleTieBreak(item).trimmingCharacters(in: .whitespaces)
    if let regex = leadingTitleArticle {
        let range = NSRange(key.startIndex..., in: key)
        key = regex.stringByReplacingMatches(in: key, options: [], range: range, withTemplate: "")
    }
    return key
}

private func libraryReleaseYear(_ item: LibraryItem) -> Int? {
    guard let releaseInfo = item.releaseInfo, let regex = releaseYearRegex else { return nil }
    let range = NSRange(releaseInfo.startIndex..., in: releaseInfo)
    guard let match = regex.firstMatch(in: releaseInfo, options: [], range: range),
          let r = Range(match.range, in: releaseInfo) else { return nil }
    return Int(releaseInfo[r])
}

public func sortLibraryItems(_ items: [LibraryItem], option: LibrarySortOption, shuffleSeed: Int = 0) -> [LibraryItem] {
    switch effectiveLibrarySortOption(option) {
    case .shuffle:
        // Assign each identity a stable rank for this shuffle. Filtering, paging
        // or receiving a progress update must not scramble the remaining tiles.
        let ranked = items.map { item in
            var hasher = Hasher()
            hasher.combine(shuffleSeed)
            hasher.combine(item.type)
            hasher.combine(item.id)
            return (item, hasher.finalize())
        }
        return ranked.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            return (lhs.0.type, lhs.0.id) < (rhs.0.type, rhs.0.id)
        }.map { $0.0 }
    case .default:
        return items
    case .addedDesc:
        return items.sorted { lhs, rhs in
            if lhs.savedAt != rhs.savedAt { return lhs.savedAt > rhs.savedAt }
            let l = libraryTitleTieBreak(lhs), r = libraryTitleTieBreak(rhs)
            if l != r { return l < r }
            return lhs.id < rhs.id
        }
    case .addedAsc:
        return items.sorted { lhs, rhs in
            if lhs.savedAt != rhs.savedAt { return lhs.savedAt < rhs.savedAt }
            let l = libraryTitleTieBreak(lhs), r = libraryTitleTieBreak(rhs)
            if l != r { return l < r }
            return lhs.id < rhs.id
        }
    case .releasedDesc:
        return items.sorted { lhs, rhs in
            let l = libraryReleaseYear(lhs), r = libraryReleaseYear(rhs)
            if l != r {
                switch (l, r) {
                case let (l?, r?): return l > r
                case (nil, _?): return false
                case (_?, nil): return true
                default: break
                }
            }
            let lt = libraryTitleTieBreak(lhs), rt = libraryTitleTieBreak(rhs)
            if lt != rt { return lt < rt }
            return lhs.id < rhs.id
        }
    case .releasedAsc:
        return items.sorted { lhs, rhs in
            let l = libraryReleaseYear(lhs), r = libraryReleaseYear(rhs)
            if l != r {
                switch (l, r) {
                case let (l?, r?): return l < r
                case (nil, _): return false
                case (_?, nil): return true
                }
            }
            let lt = libraryTitleTieBreak(lhs), rt = libraryTitleTieBreak(rhs)
            if lt != rt { return lt < rt }
            return lhs.id < rhs.id
        }
    case .titleAsc:
        return items.sorted { lhs, rhs in
            let l = libraryTitleSortKey(lhs), r = libraryTitleSortKey(rhs)
            if l != r { return l < r }
            return lhs.id < rhs.id
        }
    case .titleDesc:
        return items.sorted { lhs, rhs in
            let l = libraryTitleSortKey(lhs), r = libraryTitleSortKey(rhs)
            if l != r { return l > r }
            return lhs.id < rhs.id
        }
    }
}

public func sortLibrarySections(_ sections: [LibrarySection], option: LibrarySortOption, shuffleSeed: Int = 0) -> [LibrarySection] {
    sections.map { section in
        LibrarySection(type: section.type, displayTitle: section.displayTitle,
                       items: sortLibraryItems(section.items, option: option, shuffleSeed: shuffleSeed))
    }
}
