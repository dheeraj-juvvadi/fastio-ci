// Nuvio Desktop 0.1.44-beta, GPL-3.0. Adapted by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. HomeCatalogAddonsOrder.kt.
import Foundation

enum NuvioCatalogOrder {
    static func owner(_ key: String) -> String? {
        guard !key.hasPrefix("collection/") else { return nil }
        return key.split(separator: "/", maxSplits: 1).first.map(String.init)
    }

    /// Project the saved order without mutating the user's manual ordering.
    /// A collection between catalogs from one addon follows the whole addon.
    static func follow(addons: [String], collections: [String], reference: [String]) -> [String] {
        let positions = Dictionary(addons.enumerated().map { ($0.element, $0.offset) },
                                   uniquingKeysWith: { first, _ in first })
        let collectionIDs = Set(collections)
        var seen = Set<String>()
        var ordered: [String] = []
        var pointer = 0
        func append(_ id: String) {
            if seen.insert(id).inserted { ordered.append(id) }
        }
        for key in reference {
            if collectionIDs.contains(key) { append(key); continue }
            guard let target = positions[key] else { continue }
            while pointer <= target { append(addons[pointer]); pointer += 1 }
        }
        while pointer < addons.count { append(addons[pointer]); pointer += 1 }
        for key in collections { append(key) }

        var result: [String] = []
        var pending: [String] = []
        var previous: String?
        for key in ordered {
            if collectionIDs.contains(key) { pending.append(key); continue }
            let owner = owner(key)
            if owner != previous {
                result.append(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
            result.append(key)
            previous = owner
        }
        return result + pending
    }

    static func moving(_ key: String, in order: [String], direction: Int) -> [String]? {
        guard owner(key) == nil, let current = order.firstIndex(of: key), direction != 0 else { return nil }
        let step = direction < 0 ? -1 : 1
        var index = current + step
        while order.indices.contains(index) && owner(order[index]) == nil { index += step }
        guard order.indices.contains(index), let destination = owner(order[index]) else { return nil }
        while order.indices.contains(index + step) && owner(order[index + step]) == destination { index += step }
        var copy = order
        copy.remove(at: current)
        copy.insert(key, at: index)
        return copy
    }
}

extension HomeCatalogSection {
    func desktopTitle(showType: Bool, localize: (String) -> String = { $0 }) -> String {
        let name = catalog.name ?? catalog.id
        if title != homeShelfTitle(name: name, type: catalog.type) { return title }
        if !showType { return name }
        let type = catalog.type.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind: String
        switch type.lowercased() {
        case "movie": kind = localize("Movies")
        case "series": kind = localize("Series")
        case "anime": kind = localize("Anime")
        case "channel": kind = localize("Channels")
        case "tv": kind = localize("TV")
        default: kind = type.prefix(1).uppercased() + type.dropFirst()
        }
        guard !kind.isEmpty else { return name }
        return "\(name) - \(kind)"
    }
}
