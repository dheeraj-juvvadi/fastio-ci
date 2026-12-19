import Foundation

/// Minimal bounded EBML reader: metadata only, never decode or walk Clusters.
enum SubtitleEBML {
    struct Element {
        let id: UInt64
        let payload: Int
        let size: Int?
        var end: Int? { size.map { payload + $0 } }
    }

    static func header(_ bytes: [UInt8], at offset: Int = 0) throws -> Element {
        var cursor = offset
        let id = try integer(bytes, cursor: &cursor, identifier: true)
        let size = try integer(bytes, cursor: &cursor, identifier: false)
        return Element(id: id, payload: cursor, size: size == UInt64.max ? nil : Int(size))
    }

    private static func integer(_ bytes: [UInt8], cursor: inout Int, identifier: Bool) throws -> UInt64 {
        guard cursor >= 0, cursor < bytes.count, bytes[cursor] != 0 else { throw SubtitleSyncError.noReference }
        let first = bytes[cursor]
        var mask: UInt8 = 0x80
        var width = 1
        while first & mask == 0 { mask >>= 1; width += 1 }
        guard width <= (identifier ? 4 : 8), cursor + width <= bytes.count else { throw SubtitleSyncError.noReference }
        var value = UInt64(identifier ? first : first & (mask - 1))
        if width > 1 { for i in 1..<width { value = (value << 8) | UInt64(bytes[cursor + i]) } }
        cursor += width
        if !identifier, value == (UInt64(1) << (width * 7)) - 1 { return UInt64.max }
        return value
    }

    static func children(_ bytes: [UInt8]) -> [(id: UInt64, bytes: [UInt8])] {
        var result: [(UInt64, [UInt8])] = []
        var cursor = 0
        while cursor < bytes.count, let element = try? header(bytes, at: cursor),
              let end = element.end, end <= bytes.count, end > cursor {
            result.append((element.id, Array(bytes[element.payload..<end])))
            cursor = end
        }
        return result
    }

    static func unsigned(_ bytes: [UInt8]) -> UInt64? {
        guard !bytes.isEmpty, bytes.count <= 8 else { return nil }
        return bytes.reduce(0) { ($0 << 8) | UInt64($1) }
    }

    static func number(_ id: UInt64, in bytes: [UInt8]) -> UInt64? {
        children(bytes).first { $0.id == id }.flatMap { unsigned($0.bytes) }
    }

    static func subtitleTracks(_ bytes: [UInt8]) -> Set<UInt64> {
        Set(children(bytes).filter { $0.id == 0xae }.compactMap { entry in
            guard number(0x83, in: entry.bytes) == 17 else { return nil }
            return number(0xd7, in: entry.bytes)
        })
    }

    static func cueStarts(_ bytes: [UInt8], tracks: Set<UInt64>, scale: Double) -> [[Double]] {
        var starts: [UInt64: [Double]] = [:]
        for point in children(bytes) where point.id == 0xbb {
            guard let ticks = number(0xb3, in: point.bytes) else { continue }
            let seconds = Double(ticks) * scale / 1_000_000_000
            guard seconds.isFinite, seconds >= 0, seconds <= 360_000 else { continue }
            for position in children(point.bytes) where position.id == 0xb7 {
                guard let track = number(0xf7, in: position.bytes), tracks.contains(track),
                      starts[track, default: []].count < 20_000 else { continue }
                starts[track, default: []].append(seconds)
            }
        }
        return starts.keys.sorted().compactMap { starts[$0] }
            .filter { $0.count >= 40 }.sorted { $0.count > $1.count }.prefix(3).map { $0 }
    }
}
