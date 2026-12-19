import Foundation

/// Preview links come only from this movie's enabled addon. They never enter
/// the playback queue, source memory, resume history or the upgrade path.
enum PreviewRendition {
    private static let cuts: Set<String> = [
        "extended", "directors", "director", "cut", "theatrical", "unrated", "imax",
        "remastered", "redux", "ultimate", "special", "edition", "final", "uncut",
        "alternate", "restored", "openmatte", "matte", "dubbed", "hybrid", "3d"
    ]

    private struct Release: Equatable {
        let titleAndYear: [Substring]
        let edition: Set<String>

        init?(_ name: String) {
            let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
            guard words.last == "mkv", let year = words.indices.last(where: {
                words[$0].count == 4 && (1888...2100).contains(Int(words[$0]) ?? 0)
            }), year > 0 else { return nil }
            titleAndYear = Array(words[...year])
            edition = cuts.intersection(words[(year + 1)...].map(String.init))
        }
    }

    static func select(filename: String, playingBytes: Int64, among streams: [Stream]) -> Stream? {
        guard playingBytes >= 10_000_000_000, let movie = Release(filename) else { return nil }
        var best: Stream?
        var smallest: Int64 = 5_000_000_000
        for stream in streams {
            guard stream.isCached, let size = stream.exactSizeBytes, size < smallest,
                  let name = stream.behaviorHints?.filename,
                  StreamTitleParser.quality(in: name) == "720p",
                  Release(name) == movie, QuickStart.isLinkStream(stream),
                  let raw = stream.url, let url = URL(string: raw), url.scheme == "https",
                  url.host != nil, url.user == nil, url.password == nil else { continue }
            best = stream
            smallest = size
        }
        return best
    }

    static func candidate(client: AddonClient, id: String, filename: String, playingBytes: Int64,
                          allowRefresh: Bool) async -> Stream? {
        let response: StreamResponse?
        if allowRefresh {
            response = try? await client.streams(type: "movie", id: id)
        } else {
            response = await client.cachedMovieStreams(id: id)
        }
        guard !Task.isCancelled, let streams = response?.streams else { return nil }
        return select(filename: filename, playingBytes: playingBytes, among: streams)
    }
}
