import Compression
import Foundation

/// Private, process-local storage for an idle lineup. A worker owns the
/// conversion in both directions. Never persist or print the provider bytes.
final class LiveTVArchive: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private struct Block: Sendable {
        let length: Int
        let bytes: Data
    }

    // One string, including its length, must fit in a single block. These
    // bounds apply only to retirement. A larger feed can stay resident.
    private static let blockSize = 128 * 1024
    private static let maxPlainBytes = 96 * 1024 * 1024
    private static let maxStoredBytes = 16 * 1024 * 1024
    private static let maxChannels = 250_000
    private static let maxProgrammes = 1_000_000

    private let blocks: [Block]
    private let channelCount: Int
    private let mappingCount: Int
    let byteCount: Int

    private init(_ writer: Writer, channelCount: Int, mappingCount: Int) {
        blocks = writer.blocks
        byteCount = writer.storedBytes
        self.channelCount = channelCount
        self.mappingCount = mappingCount
    }

    // The last owner may be the store switching away from a packed source.
    // Retire its compressed buffers on the same queue as the live index.
    deinit {
        if !blocks.isEmpty { IPTVRetirement.retire(blocks) }
    }

    var description: String { "<private Live TV archive>" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["byteCount": byteCount]) }

    static func pack(index: IPTVChannelIndex, guide: IPTVGuide) throws -> Self {
        try Task.checkCancellation()
        let mappings = guide.schedules
        guard index.channels.count <= maxChannels, mappings.count <= maxChannels else { throw IPTVError.tooLarge }
        var writer = Writer()
        for (offset, channel) in index.channels.enumerated() {
            if offset & 127 == 0 { try Task.checkCancellation() }
            try writer.string(channel.id)
            try writer.string(channel.name)
            try writer.string(channel.group)
            try writer.string(channel.guideID)
            // Compact channels have already round-tripped these immutable
            // bytes through the same strict URL decoder at import. Reading
            // channel.url instead would parse every stream twice on departure.
            if let spelling = channel.validatedArchiveSpelling {
                try writer.number(UInt8(0))
                try writer.string(spelling)
                continue
            }
            let url = channel.url
            let base = url.baseURL?.absoluteString
            let spelling = url.relativeString
            // Check the exact inverse before the owner can release a URL.
            let restored = try address(spelling, base: base)
            guard restored == url, restored.baseURL == url.baseURL,
                  restored.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) else { throw IPTVError.archive }
            try writer.number(UInt8(base == nil ? 0 : 1))
            if let base { try writer.string(base) }
            try writer.string(spelling)
        }

        // Encode a shared schedule only once, even for thousands of aliases.
        // A channel position saves writing a second copy of its opaque ID.
        var references: [ObjectIdentifier: Int] = [:]
        var remaining = maxProgrammes
        for (id, schedule) in mappings {
            try Task.checkCancellation()
            if let position = index.position(of: id), index.channels[position].id.utf8.elementsEqual(id.utf8) {
                try writer.number(UInt32(position + 1))
            } else {
                try writer.number(UInt32(0))
                try writer.string(id)
            }
            let key = ObjectIdentifier(schedule)
            if let reference = references[key] {
                try writer.number(UInt32(reference))
                continue
            }
            let reference = references.count
            references[key] = reference
            try writer.number(UInt32(reference))
            guard schedule.programmes.count <= remaining else { throw IPTVError.tooLarge }
            remaining -= schedule.programmes.count
            try writer.number(UInt32(schedule.programmes.count))
            for (offset, programme) in schedule.programmes.enumerated() {
                if offset & 127 == 0 { try Task.checkCancellation() }
                try writer.string(programme.title)
                try writer.number(programme.start.timeIntervalSinceReferenceDate.bitPattern)
                try writer.number(programme.stop.timeIntervalSinceReferenceDate.bitPattern)
            }
        }
        try writer.flush()
        try Task.checkCancellation()
        return Self(writer, channelCount: index.channels.count, mappingCount: mappings.count)
    }

    func unpack() throws -> (index: IPTVChannelIndex, guide: IPTVGuide) {
        try Task.checkCancellation()
        var reader = Reader(blocks: blocks)
        var channels: [IPTVChannel] = []
        channels.reserveCapacity(channelCount)
        for offset in 0..<channelCount {
            if offset & 127 == 0 { try Task.checkCancellation() }
            let id = try reader.string()
            let name = try reader.string()
            let group = try reader.string()
            let guideID = try reader.string()
            let hasBase = try reader.number(UInt8.self)
            guard hasBase <= 1 else { throw IPTVError.archive }
            if hasBase == 1 {
                let base = try reader.string()
                let url = try Self.address(reader.string(), base: base)
                channels.append(IPTVChannel(id: id, name: name, group: group, guideID: guideID, url: url))
            } else {
                channels.append(try IPTVChannel(id: id, name: name, group: group, guideID: guideID,
                                                archivedSpelling: reader.string()))
            }
        }
        try Task.checkCancellation()
        let index = try IPTVChannelIndex(channels: channels) { try Task.checkCancellation() }
        var schedules: [String: IPTVGuide.Schedule] = [:]
        schedules.reserveCapacity(mappingCount)
        var references: [IPTVGuide.Schedule] = []
        var remaining = Self.maxProgrammes
        for _ in 0..<mappingCount {
            try Task.checkCancellation()
            let slot = Int(try reader.number(UInt32.self))
            guard slot <= channels.count else { throw IPTVError.archive }
            let id = slot == 0 ? try reader.string() : channels[slot - 1].id
            let reference = Int(try reader.number(UInt32.self))
            guard reference <= references.count else { throw IPTVError.archive }
            if reference == references.count {
                let count = Int(try reader.number(UInt32.self))
                guard count <= remaining else { throw IPTVError.archive }
                remaining -= count
                var programmes: [IPTVProgramme] = []
                programmes.reserveCapacity(count)
                for offset in 0..<count {
                    if offset & 127 == 0 { try Task.checkCancellation() }
                    let title = try reader.string()
                    let start = try reader.date()
                    let stop = try reader.date()
                    programmes.append(IPTVProgramme(title: title, start: start, stop: stop))
                }
                references.append(IPTVGuide.Schedule(programmes))
            }
            schedules[id] = references[reference]
        }
        try Task.checkCancellation()
        guard schedules.count == mappingCount, reader.finished else { throw IPTVError.archive }
        return (index, IPTVGuide(schedules: schedules))
    }

    private static func address(_ spelling: String, base: String?) throws -> URL {
        guard spelling.utf8.count <= blockSize - 4, (base?.utf8.count ?? 0) <= blockSize - 4 else {
            throw IPTVError.tooLarge
        }
        let parsed: URL?
        if let base {
            guard let root = URL(string: base, encodingInvalidCharacters: false) else { throw IPTVError.archive }
            parsed = URL(string: spelling, relativeTo: root)
        } else {
            parsed = URL(string: spelling, encodingInvalidCharacters: false)
        }
        guard let parsed, parsed.relativeString.utf8.elementsEqual(spelling.utf8) else { throw IPTVError.archive }
        return parsed
    }

    /// Independent LZFSE frames bound both cancellation latency and scratch
    /// memory. Incompressible blocks stay raw and are identified by length.
    private struct Writer {
        private var pending = [UInt8](repeating: 0, count: blockSize)
        private var filled = 0
        private var encoded = [UInt8](repeating: 0, count: blockSize)
        private var scratch: [UInt8] = []
        private var plainBytes = 0
        private(set) var storedBytes = 0
        private(set) var blocks: [Block] = []

        mutating func number<T: FixedWidthInteger>(_ value: T) throws {
            let count = MemoryLayout<T>.size
            if count > blockSize - filled { try flush() }
            pending.withUnsafeMutableBytes { $0.storeBytes(of: value.littleEndian, toByteOffset: filled, as: T.self) }
            filled += count
        }

        mutating func string(_ value: String) throws {
            let bytes = value.utf8
            let count = bytes.count
            guard count <= blockSize - 4 else { throw IPTVError.tooLarge }
            if count + 4 > blockSize - filled { try flush() }
            // The prefix and payload always fit together. Copy the UTF-8
            // view directly, including non-contiguous and empty strings.
            let start = filled + 4
            let end = start + count
            pending.withUnsafeMutableBytes { block in
                block.storeBytes(of: UInt32(count).littleEndian, toByteOffset: filled, as: UInt32.self)
                if count > 0 {
                    UnsafeMutableRawBufferPointer(rebasing: block[start..<end]).copyBytes(from: bytes)
                }
            }
            filled = end
        }

        mutating func flush() throws {
            guard filled > 0 else { return }
            try Task.checkCancellation()
            guard filled <= maxPlainBytes - plainBytes else { throw IPTVError.tooLarge }
            if scratch.isEmpty {
                scratch = [UInt8](repeating: 0, count: compression_encode_scratch_buffer_size(COMPRESSION_LZFSE))
            }
            let length = filled
            let size = pending.withUnsafeBufferPointer { source in
                encoded.withUnsafeMutableBufferPointer { output in
                    scratch.withUnsafeMutableBytes { workspace in
                        compression_encode_buffer(output.baseAddress!, length, source.baseAddress!,
                                                  length, workspace.baseAddress, COMPRESSION_LZFSE)
                    }
                }
            }
            // Never copy unused capacity or the previous frame's tail.
            let payload = size > 0 && size < length ? Data(encoded.prefix(size)) : Data(pending.prefix(length))
            guard payload.count <= maxStoredBytes - storedBytes else { throw IPTVError.tooLarge }
            blocks.append(Block(length: length, bytes: payload))
            storedBytes += payload.count
            plainBytes += length
            filled = 0
        }
    }

    private struct Reader {
        let blocks: [Block]
        private var next = 0
        private var plain = Data()
        private var cursor = 0
        var finished: Bool { next == blocks.count && cursor == plain.count }

        init(blocks: [Block]) { self.blocks = blocks }

        mutating func number<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            if cursor == plain.count { try advance() }
            let width = MemoryLayout<T>.size
            guard width <= plain.count - cursor else { throw IPTVError.archive }
            let value = plain.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: type) }
            cursor += width
            return T(littleEndian: value)
        }

        mutating func string() throws -> String {
            let count = Int(try number(UInt32.self))
            guard count <= plain.count - cursor else { throw IPTVError.archive }
            let value = plain.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                String(validating: bytes[cursor..<(cursor + count)], as: UTF8.self)
            }
            guard let value else { throw IPTVError.archive }
            cursor += count
            return value
        }

        mutating func date() throws -> Date {
            Date(timeIntervalSinceReferenceDate: Double(bitPattern: try number(UInt64.self)))
        }

        private mutating func advance() throws {
            try Task.checkCancellation()
            guard next < blocks.count else { throw IPTVError.archive }
            let block = blocks[next]
            guard (1...blockSize).contains(block.length), (1...block.length).contains(block.bytes.count) else {
                throw IPTVError.archive
            }
            if block.length == block.bytes.count {
                plain = block.bytes
            } else {
                // An extra byte makes a longer-than-declared frame detectable.
                plain = Data(count: block.length + 1)
                let decoded = block.bytes.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                    plain.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                        compression_decode_buffer(output.bindMemory(to: UInt8.self).baseAddress!, output.count,
                            source.bindMemory(to: UInt8.self).baseAddress!, source.count, nil, COMPRESSION_LZFSE)
                    }
                }
                guard decoded == block.length else { throw IPTVError.archive }
                plain.removeLast()
            }
            next += 1
            cursor = 0
        }
    }
}
