import Foundation
import Testing
@testable import Fastio

extension LiveTVChannelIndexTests {
    private func searchIndex(_ names: [String]) -> IPTVChannelIndex {
        let url = URL(fileURLWithPath: "/dev/null")
        return IPTVChannelIndex(channels: names.enumerated().map { position, name in
            IPTVChannel(id: String(position), name: name, group: position.isMultiple(of: 2) ? "Even" : "Odd",
                        guideID: "", url: url)
        })
    }

    @Test func asciiSearchChecksNameBoundariesAndKeepsLineupOrder() async throws {
        var names = Array(repeating: "Off duty", count: 131)
        names[1] = "BB"
        names[2] = "C News"
        names[62] = "BBC nEwS HD"
        names[63] = "bbc news / BBC NEWS"
        names[64] = "Local BBC News"
        names[130] = "bBc NeWs"
        let index = searchIndex(names)
        let rows = try await index.matches(group: "", query: "bBC nEws", favorites: nil)
        #expect(rows.indices.map(rows.position(at:)) == [62, 63, 64, 130])
        let crossing = try await index.matches(group: "", query: "news / bbc newslocal", favorites: nil)
        #expect(crossing.isEmpty)
        let dense = try await index.matches(group: "", query: "OFF DUTY", favorites: nil)
        #expect(dense.indices.map(dense.position(at:)) == names.indices.filter { names[$0] == "Off duty" })
    }

    @Test func fallbackRowsAndUnicodeQueriesMatchTheLocalizedReference() async throws {
        var names = Array(repeating: "Local", count: 131)
        // Some blocks have no ASCII match for "news". Their first and last
        // fallback rows must still be checked, including the partial tail.
        names[0] = "Café NEWS"
        names[1] = "Cafe\u{301} News"
        names[63] = "東京 News"
        names[64] = "NEWS"
        names[65] = "Straße"
        names[66] = "İstanbul"
        names[127] = "News\tHD"
        names[128] = "Ñu News"
        names[129] = ""
        names[130] = "News\u{0}Radio"
        let index = searchIndex(names)
        for query in ["nEwS", "cafe", "CAFÉ", "cafe\u{301}", "東京", "STRASSE", "istanbul", "Ñu", "HD", "\u{0}"] {
            let expected = names.indices.filter { names[$0].range(of: query, options: .caseInsensitive, locale: .current) != nil }
            let rows = try await index.matches(group: "", query: query, favorites: nil)
            #expect(rows.indices.map(rows.position(at:)) == expected, "Query \(query.debugDescription)")
        }
        let noBytes = searchIndex(["", "東京 News", "Café"])
        let onlyFallback = try await noBytes.matches(group: "", query: "news", favorites: nil)
        #expect(onlyFallback.map(\.id) == ["1"])
        let marked = try await index.matches(group: "", query: "news", favorites: ["0", "63", "66", "128", "130"])
        #expect(marked.indices.map(marked.position(at:)) == [0, 63, 128, 130])
    }

    @Test func emptySearchReturnsTheGroupAndWhitespaceRemainsLiteral() async throws {
        let names = ["", "News", "News HD", "News  HD", "News\tHD", " ", "  ", "\n", "Café HD"]
        let index = searchIndex(names)
        let all = try await index.matches(group: "", query: "", favorites: nil)
        #expect(all.index === index)
        #expect(all.indices.map(all.position(at:)) == Array(names.indices))
        #expect(try await IPTVChannelIndex.empty.matches(group: "", query: "News", favorites: nil).isEmpty)
        let group = try await index.matches(group: "Even", query: "", favorites: nil)
        #expect(group.indices.map(group.position(at:)) == [0, 2, 4, 6, 8])
        for query in [" ", "  ", "\t", "\n", " News", "HD "] {
            let expected = names.indices.filter { names[$0].range(of: query, options: .caseInsensitive, locale: .current) != nil }
            let rows = try await index.matches(group: "", query: query, favorites: nil)
            #expect(rows.indices.map(rows.position(at:)) == expected, "Query \(query.debugDescription)")
        }
    }

    @MainActor @Test func groupAndFavoritesIntersectBeforePublishingSearchResults() async throws {
        var names = Array(repeating: "News", count: 140)
        names[2] = "Sport"
        names[128] = "Météo News"
        let index = searchIndex(names)
        let favorites: Set<String> = ["138", "128", "129", "64", "2", "0", "removed"]
        let filters = LiveTVFilters()
        filters.group = "Even"
        filters.favorites = true
        filters.query = "NEWS"
        let request = LiveTVFilters.Request(lineup: index.id, group: filters.group, query: filters.query, favorites: favorites)
        await filters.filter(request, in: index)
        let result = try #require(filters.result)
        #expect(result.request == request)
        #expect(result.channels.index === index)
        #expect(result.channels.map(\.id) == ["0", "64", "128", "138"])
        let marked = try await index.matches(group: "Even", query: "", favorites: favorites)
        #expect(marked.map(\.id) == ["0", "2", "64", "128", "138"])
        #expect(try await index.matches(group: "Even", query: "NEWS", favorites: []).isEmpty)
        #expect(try await index.matches(group: "Missing", query: "NEWS", favorites: favorites).isEmpty)
    }

    @Test func thirtyThousandChannelsReturnTheExactElevenSearchPositions() async throws {
        let url = URL(fileURLWithPath: "/dev/null")
        let index = IPTVChannelIndex(channels: (0..<30_000).map { number in
            IPTVChannel(id: "ch\(number)", name: "Fixture Channel \(number)", group: "Group \(number % 300)",
                        guideID: "", url: url)
        })
        let rows = try await index.matches(group: "", query: "channel 2999", favorites: nil)
        #expect(rows.index === index)
        #expect(rows.indices.map(rows.position(at:)) == [2_999] + Array(29_990...29_999))
        let group = try await index.matches(group: "Group 299", query: "ChAnNeL 2999", favorites: nil)
        #expect(group.indices.map(group.position(at:)) == [2_999, 29_999])
    }

    @Test func cancelledSearchStopsEvenWhenEveryBlockMisses() async {
        let index = searchIndex(Array(repeating: "Station", count: 130))
        let search = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await index.matches(group: "", query: "missing", favorites: nil)
        }
        await #expect(throws: CancellationError.self) { try await search.value }
    }
}
