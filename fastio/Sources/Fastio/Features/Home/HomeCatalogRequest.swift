import Foundation

struct HomeCatalogRequestIdentity: Hashable {
    let id: String
    let manifestURL: String
    let catalog: AddonCatalog
}

extension HomeCatalogSection {
    /// Stable shelf IDs remain preference keys; the request identity also tracks
    /// manifest changes (including legal genres) and transport changes.
    var requestIdentity: HomeCatalogRequestIdentity {
        HomeCatalogRequestIdentity(id: id, manifestURL: addon.manifestURL, catalog: catalog)
    }

    var resolvedGenre: String? {
        let options = (catalog.genreExtra?.options ?? []).filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let requested = AddonClient.splitExtra(catalog.id).query.first { $0.0 == "genre" }?.1
        if let requested, options.contains(requested) { return requested }
        return catalog.genreExtra?.isRequired == true ? options.first : nil
    }

    var requestCatalogID: String {
        let (id, extras) = AddonClient.splitExtra(catalog.id)
        var resolved = extras.filter { $0.0 != "genre" }
        if let genre = resolvedGenre { resolved.append(("genre", genre)) }
        guard !resolved.isEmpty else { return id }
        return id + "?" + resolved.map {
            AddonClient.percentEncodeQueryComponent($0.0) + "=" + AddonClient.percentEncodeQueryComponent($0.1)
        }.joined(separator: "&")
    }
}
