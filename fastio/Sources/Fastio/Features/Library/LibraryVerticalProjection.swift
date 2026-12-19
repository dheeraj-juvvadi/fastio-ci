import Foundation

// MARK: - Vertical projection (port of `buildLibraryVerticalProjection`)
//
// The VERTICAL layout flattens every saved item, dedupes by "type:id", exposes
// the distinct types as a filter, then sorts the filtered list. The source's
// per-provider "List" filter only applies to remote tracking sources; the local
// source has no section filter, so `availableSections` is empty here.

public struct LibraryVerticalEntry: Identifiable, Hashable, Sendable {
    public var id: String { item.displayKey }
    public var item: LibraryItem
    public var section: String

    public init(item: LibraryItem, section: String) {
        self.item = item
        self.section = section
    }
}

public struct LibraryVerticalProjection: Sendable {
    public var availableSections: [LibrarySection]
    public var selectedSectionKey: String?
    public var availableTypes: [String]
    public var selectedType: String?
    public var entries: [LibraryVerticalEntry]

    public init(
        availableSections: [LibrarySection] = [],
        selectedSectionKey: String? = nil,
        availableTypes: [String] = [],
        selectedType: String? = nil,
        entries: [LibraryVerticalEntry] = []
    ) {
        self.availableSections = availableSections
        self.selectedSectionKey = selectedSectionKey
        self.availableTypes = availableTypes
        self.selectedType = selectedType
        self.entries = entries
    }
}

private func normalizedLibraryType(_ value: String) -> String {
    value.trimmingCharacters(in: .whitespaces).lowercased()
}

public func buildLibraryVerticalProjection(
    sections: [LibrarySection],
    selectedType: String?,
    sortOption: LibrarySortOption
) -> LibraryVerticalProjection {
    let baseEntries = sections.flatMap { section in
        section.items.map { LibraryVerticalEntry(item: $0, section: section.type) }
    }

    // Deduplicate by display key, first occurrence wins.
    var deduped: [String: LibraryVerticalEntry] = [:]
    var order: [String] = []
    for entry in baseEntries where deduped[entry.item.displayKey] == nil {
        deduped[entry.item.displayKey] = entry
        order.append(entry.item.displayKey)
    }

    let availableTypes = Set(order.compactMap { key -> String? in
        guard let entry = deduped[key] else { return nil }
        return normalizedLibraryType(entry.item.type)
    }).filter { !$0.isEmpty }.sorted()

    let effectiveType = selectedType.map(normalizedLibraryType).flatMap { availableTypes.contains($0) ? $0 : nil }

    let filtered = order.compactMap { deduped[$0] }.filter { entry in
        effectiveType == nil || normalizedLibraryType(entry.item.type) == effectiveType
    }

    let entryByKey = Dictionary(uniqueKeysWithValues: filtered.map { ($0.item.displayKey, $0) })
    let sorted = sortLibraryItems(filtered.map(\.item), option: sortOption)
        .compactMap { entryByKey[$0.displayKey] }

    return LibraryVerticalProjection(
        availableSections: [],
        selectedSectionKey: nil,
        availableTypes: availableTypes,
        selectedType: effectiveType,
        entries: sorted
    )
}
