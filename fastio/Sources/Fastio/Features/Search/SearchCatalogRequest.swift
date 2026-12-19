import Foundation

struct SearchCatalogRequest: Identifiable, Sendable {
    let addon: InstalledAddon
    let catalog: AddonCatalog
    var id: String { "\(addon.id.uuidString):\(catalog.type):\(catalog.id)" }
    var title: String { "\(catalog.name ?? catalog.id) • \(discoverTypeLabel(catalog.type))" }

    func section(items: [MediaItem]) -> DiscoverSearchSection {
        DiscoverSearchSection(id: id, title: title, addonName: addon.name,
                              type: catalog.type, catalogID: catalog.id,
                              manifestURL: addon.manifestURL, items: items)
    }

    func fetch(query: String, skip: Int = 0) async -> SearchPageResult {
        guard let client = AddonClient(urlString: addon.manifestURL) else {
            return SearchPageResult(items: [], error: "Invalid addon address. Repair it in Settings.")
        }
        do {
            let response = try await client.search(type: catalog.type, id: catalog.id,
                                                   query: query, skip: skip > 0 ? skip : nil)
            return SearchPageResult(items: response.metas, error: nil)
        } catch {
            // Network descriptions can contain configured addon credentials.
            return SearchPageResult(items: [], error: "This addon could not return results. Try again.")
        }
    }
}

struct SearchPageResult: Sendable {
    let items: [MediaItem]
    let error: String?
}

struct SearchGroupFailure: Identifiable {
    let id: String
    let title: String
    let message: String
}

struct SearchAddonFilter: Identifiable {
    let id: UUID
    let name: String
}
