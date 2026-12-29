import Foundation

actor SubtitleMkvIndex {
    typealias SpotReader = @Sendable (URLRequest, Range<Int64>) async throws -> Data

    private let url: URL
    private let requestHeaders: [String: String]
    private let readSpot: SpotReader
    private var remaining = 320 * 1024
    private var requests = 0
    private var prefix: [UInt8] = []

    init(url: URL, requestHeaders: [String: String] = [:], readSpot: SpotReader? = nil) {
        self.url = url
        self.requestHeaders = requestHeaders
        self.readSpot = readSpot ?? { request, range in
            try await SubtitleSyncFetch.read(request, range: range, limit: range.count)
        }
    }

    func read() async throws -> [[Double]] {
        prefix = try await fetch(at: 0, count: 64 * 1024)
        let ebml = try SubtitleEBML.header(prefix)
        guard ebml.id == 0x1a45dfa3, let next = ebml.end else { throw SubtitleSyncError.noReference }
        let segment = try SubtitleEBML.header(prefix, at: next)
        guard segment.id == 0x18538067 else { throw SubtitleSyncError.noReference }
        let segmentStart = Int64(segment.payload)
        var locations: [UInt64: Int64] = [:]
        var cursor = segment.payload
        while cursor < prefix.count, let element = try? SubtitleEBML.header(prefix, at: cursor) {
            if element.id == 0x1f43b675 { break } // Cluster: no scanning or decoding.
            locations[element.id] = Int64(cursor)
            guard let end = element.end, end <= prefix.count, end > cursor else { break }
            cursor = end
        }
        if let seekOffset = locations[0x114d9b74] {
            let seek = try await element(at: seekOffset, id: 0x114d9b74)
            for entry in SubtitleEBML.children(seek) where entry.id == 0x4dbb {
                guard let id = SubtitleEBML.number(0x53ab, in: entry.bytes),
                      [UInt64(0x1549a966), 0x1654ae6b, 0x1c53bb6b].contains(id),
                      let position = SubtitleEBML.number(0x53ac, in: entry.bytes),
                      position <= UInt64(Int64.max - segmentStart) else { continue }
                locations[id] = segmentStart + Int64(position)
            }
        }
        guard let tracksOffset = locations[0x1654ae6b], let cuesOffset = locations[0x1c53bb6b],
              let infoOffset = locations[0x1549a966] else { throw SubtitleSyncError.noReference }
        let info = try await element(at: infoOffset, id: 0x1549a966)
        let scale = Double(SubtitleEBML.number(0x2ad7b1, in: info) ?? 1_000_000)
        guard scale > 0, scale <= 1_000_000_000 else { throw SubtitleSyncError.noReference }
        let tracks = SubtitleEBML.subtitleTracks(try await element(at: tracksOffset, id: 0x1654ae6b))
        guard !tracks.isEmpty else { throw SubtitleSyncError.noReference }
        let cues = try await element(at: cuesOffset, id: 0x1c53bb6b)
        let result = SubtitleEBML.cueStarts(cues, tracks: tracks, scale: scale)
        guard !result.isEmpty else { throw SubtitleSyncError.noReference }
        return result
    }

    private func element(at offset: Int64, id: UInt64) async throws -> [UInt8] {
        guard offset >= 0 else { throw SubtitleSyncError.noReference }
        if offset < Int64(prefix.count),
           let header = try? SubtitleEBML.header(prefix, at: Int(offset)), header.id == id,
           let end = header.end, end <= prefix.count {
            return Array(prefix[header.payload..<end])
        }
        let headerBytes = try await fetch(at: offset, count: 16)
        let header = try SubtitleEBML.header(headerBytes)
        guard header.id == id, let size = header.size else { throw SubtitleSyncError.noReference }
        guard size <= remaining else { throw SubtitleSyncError.tooLarge }
        return try await fetch(at: offset + Int64(header.payload), count: size)
    }

    private func fetch(at offset: Int64, count: Int) async throws -> [UInt8] {
        try Task.checkCancellation()
        guard offset >= 0, count >= 0, count <= remaining, requests < 9,
              offset <= Int64.max - Int64(count) else { throw SubtitleSyncError.tooLarge }
        guard count > 0 else { return [] }
        remaining -= count
        requests += 1
        let range = offset..<(offset + Int64(count))
        let request = try SubtitleSyncFetch.request(url, range: range, requestHeaders: requestHeaders)
        let data = try await readSpot(request, range)
        try Task.checkCancellation()
        guard data.count <= count else { throw SubtitleSyncError.tooLarge }
        return Array(data)
    }
}
