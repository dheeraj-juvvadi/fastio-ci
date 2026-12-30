import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// One compressed keyframe and the codec record needed to read it.
struct SceneMovieSample: Equatable, Sendable {
    /// Keyframes with an equal format can share one decompression session.
    struct Format: Hashable, Sendable {
        let codec: CMVideoCodecType
        let width: Int
        let height: Int
        /// The avcC or hvcC record, byte for byte.
        let config: Data
        /// Where each parameter set sits inside the record.
        let parameterSets: [Range<Int>]
        /// Bytes in the length that precedes every unit of the payload.
        let lengthSize: Int

        /// Already a thumbnail, so the media engine has nothing to save.
        var fitsThumbnail: Bool { width <= 320 && height <= 180 }
    }

    let format: Format
    let payload: Data
}

extension SceneMovieSample {
    /// Reads the helper's one-picture MP4. Anything else is nil: another
    /// codec, profile or sample entry, a damaged box, or a picture that needs
    /// other pictures. FFmpeg then gets the same packet, untouched.
    init?(_ packet: Data) {
        guard let found = packet.withUnsafeBytes({ (raw: UnsafeRawBufferPointer) in
            SceneMovieReader(bytes: raw).keyframe()
        }) else { return nil }
        format = found.format
        // A slice shares the packet's storage. The record is a copy instead,
        // so a kept session never holds a whole packet in memory.
        payload = packet.dropFirst(found.payload.lowerBound).prefix(found.payload.count)
    }

    /// The payload already has the length-prefixed layout VideoToolbox reads.
    func buffer(_ description: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let reserved = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: payload.count, flags: 0, blockBufferOut: &block)
        guard reserved == noErr, let bytes = block else { return nil }
        let copied = payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: bytes, offsetIntoDestination: 0,
                                                 dataLength: raw.count)
        }
        guard copied == noErr else { return nil }
        var size = payload.count
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: bytes, formatDescription: description, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample)
        return status == noErr ? sample : nil
    }
}

extension SceneMovieSample.Format {
    /// Built from the codec record. The parameter sets inside it also supply
    /// the colour matrix, cropping and pixel shape.
    func videoDescription() -> CMVideoFormatDescription? {
        var made: CMFormatDescription?
        let status = config.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> OSStatus in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            let sets = parameterSets.map { base + $0.lowerBound }
            let sizes = parameterSets.map { $0.count }
            if codec == kCMVideoCodecType_HEVC {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: sets,
                    parameterSetSizes: sizes, nalUnitHeaderLength: Int32(lengthSize), extensions: nil,
                    formatDescriptionOut: &made)
            }
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: sets.count, parameterSetPointers: sets,
                parameterSetSizes: sizes, nalUnitHeaderLength: Int32(lengthSize), formatDescriptionOut: &made)
        }
        guard status == noErr, let parsed = made else { return nil }
        // A record that disagrees with its own sample entry is not trusted.
        let coded = CMVideoFormatDescriptionGetDimensions(parsed)
        guard Int(coded.width) == width, Int(coded.height) == height else { return nil }
        var extensions = CMFormatDescriptionGetExtensions(parsed) as? [String: Any] ?? [:]
        let name = codec == kCMVideoCodecType_HEVC ? "hvcC" : "avcC"
        let atoms: [String: Data] = [name: config]
        extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] = atoms
        var described: CMVideoFormatDescription?
        let created = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: codec, width: Int32(width), height: Int32(height),
            extensions: extensions as CFDictionary, formatDescriptionOut: &described)
        return created == noErr ? described : nil
    }
}

/// Every size and offset in here came from a file. Each read is checked
/// against the bytes that are really present.
private struct SceneMovieReader {
    struct Box {
        let kind: String
        let body: Range<Int>
    }

    /// The fixed fields of a video sample entry, before its codec record.
    private static let entryHeader = 78

    let bytes: UnsafeRawBufferPointer

    func keyframe() -> (format: SceneMovieSample.Format, payload: Range<Int>)? {
        let whole = 0..<bytes.count
        guard let top = boxes(in: whole), top.first?.kind == "ftyp",
              let payload = only("mdat", in: whole), !payload.isEmpty,
              let table = descend(["moov", "trak", "mdia", "minf", "stbl"], in: whole),
              locates(payload, in: table), let format = readFormat(in: table),
              holdsKeyframe(payload, format: format) else { return nil }
        return (format, payload)
    }

    private func number(at offset: Int, width: Int = 4) -> Int? {
        guard offset >= 0, offset <= bytes.count - width else { return nil }
        var value = 0
        for index in offset..<(offset + width) { value = value << 8 | Int(bytes[index]) }
        return value
    }

    /// Boxes that exactly fill a range. A 64-bit or open-ended size has no
    /// place in a one-picture movie, so both count as damage.
    private func boxes(in range: Range<Int>) -> [Box]? {
        var found: [Box] = []
        var offset = range.lowerBound
        while offset < range.upperBound {
            let room = range.upperBound - offset
            guard found.count < 64, room >= 8,
                  let size = number(at: offset), size >= 8, size <= room else { return nil }
            let kind = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            found.append(Box(kind: kind, body: (offset + 8)..<(offset + size)))
            offset += size
        }
        return found
    }

    private func only(_ kind: String, in range: Range<Int>) -> Range<Int>? {
        guard let found = boxes(in: range)?.filter({ $0.kind == kind }), found.count == 1 else { return nil }
        return found[0].body
    }

    private func descend(_ path: [String], in range: Range<Int>) -> Range<Int>? {
        var inner = range
        for kind in path {
            guard let next = only(kind, in: inner) else { return nil }
            inner = next
        }
        return inner
    }

    /// The sample table must describe exactly the one picture in mdat.
    private func locates(_ payload: Range<Int>, in table: Range<Int>) -> Bool {
        guard let sizes = only("stsz", in: table), sizes.count == 12,
              number(at: sizes.lowerBound + 4) == payload.count, number(at: sizes.lowerBound + 8) == 1,
              let offsets = only("stco", in: table), offsets.count == 12,
              number(at: offsets.lowerBound + 4) == 1,
              number(at: offsets.lowerBound + 8) == payload.lowerBound else { return false }
        return true
    }

    private func readFormat(in table: Range<Int>) -> SceneMovieSample.Format? {
        guard let list = only("stsd", in: table), list.count > 8, number(at: list.lowerBound + 4) == 1,
              let entries = boxes(in: (list.lowerBound + 8)..<list.upperBound), entries.count == 1,
              let entry = entries.first, entry.body.count > Self.entryHeader,
              let width = number(at: entry.body.lowerBound + 24, width: 2), (1...4096).contains(width),
              let height = number(at: entry.body.lowerBound + 26, width: 2), (1...4096).contains(height),
              width * height <= 4096 * 2304,
              let details = boxes(in: (entry.body.lowerBound + Self.entryHeader)..<entry.body.upperBound),
              details.count == 1, let record = details.first, record.body.count <= 65_536 else { return nil }
        let nested = SceneMovieReader(bytes: UnsafeRawBufferPointer(rebasing: bytes[record.body]))
        let codec: CMVideoCodecType
        let found: (sets: [Range<Int>], lengthSize: Int)?
        switch (entry.kind, record.kind) {
        case ("avc1", "avcC"), ("avc3", "avcC"):
            codec = kCMVideoCodecType_H264
            found = nested.avcRecord()
        case ("hvc1", "hvcC"), ("hev1", "hvcC"):
            codec = kCMVideoCodecType_HEVC
            found = nested.hevcRecord()
        default: return nil
        }
        guard let parsed = found, parsed.sets.count <= 64 else { return nil }
        return SceneMovieSample.Format(codec: codec, width: width, height: height, config: Data(nested.bytes),
                                       parameterSets: parsed.sets, lengthSize: parsed.lengthSize)
    }

    /// Parameter sets, each behind a 16-bit length.
    private func units(_ count: Int, at offset: inout Int) -> [Range<Int>]? {
        var found: [Range<Int>] = []
        for _ in 0..<count {
            guard let size = number(at: offset, width: 2), size >= 2,
                  size <= bytes.count - offset - 2 else { return nil }
            found.append((offset + 2)..<(offset + 2 + size))
            offset += 2 + size
        }
        return found
    }

    private func unitKind(at offset: Int, hevc: Bool) -> Int {
        hevc ? Int(bytes[offset] >> 1) & 63 : Int(bytes[offset]) & 31
    }

    /// avcC for baseline, main or high, which are always 8-bit 4:2:0.
    private func avcRecord() -> (sets: [Range<Int>], lengthSize: Int)? {
        guard bytes.count >= 7, bytes[0] == 1, [66, 77, 100].contains(bytes[1]), bytes[4] & 3 != 2 else { return nil }
        var offset = 6
        guard let sequence = units(Int(bytes[5] & 31), at: &offset), !sequence.isEmpty,
              let count = number(at: offset, width: 1) else { return nil }
        offset += 1
        guard let picture = units(count, at: &offset), !picture.isEmpty,
              sequence.allSatisfy({ unitKind(at: $0.lowerBound, hevc: false) == 7 }),
              picture.allSatisfy({ unitKind(at: $0.lowerBound, hevc: false) == 8 }) else { return nil }
        return (sequence + picture, Int(bytes[4] & 3) + 1)
    }

    /// hvcC for Main, Main 10 or Main Still Picture: 4:2:0 at up to 10 bits.
    private func hevcRecord() -> (sets: [Range<Int>], lengthSize: Int)? {
        guard bytes.count >= 23, bytes[0] == 1, (1...3).contains(bytes[1] & 31), bytes[16] & 3 == 1,
              bytes[17] & 7 <= 2, bytes[18] & 7 <= 2, bytes[21] & 3 != 2 else { return nil }
        var arrays: [Int: [Range<Int>]] = [:]
        var offset = 23
        for _ in 0..<Int(bytes[22]) {
            guard let kind = number(at: offset, width: 1),
                  let count = number(at: offset + 1, width: 2) else { return nil }
            offset += 3
            guard let found = units(count, at: &offset) else { return nil }
            arrays[kind & 63, default: []] += found
        }
        // VideoToolbox wants the video, sequence and picture sets in order.
        var sets: [Range<Int>] = []
        for kind in 32...34 {
            guard let found = arrays[kind], !found.isEmpty,
                  found.allSatisfy({ unitKind(at: $0.lowerBound, hevc: true) == kind }) else { return nil }
            sets += found
        }
        return (sets, Int(bytes[21] & 3) + 1)
    }

    /// One picture that stands on its own. Parameter sets repeated beside it
    /// must match the record, because the record is all the session is given.
    private func holdsKeyframe(_ payload: Range<Int>, format: SceneMovieSample.Format) -> Bool {
        let hevc = format.codec == kCMVideoCodecType_HEVC
        var offset = payload.lowerBound
        var count = 0, slices = 0
        while offset < payload.upperBound {
            let start = offset + format.lengthSize
            guard count < 4096, let size = number(at: offset, width: format.lengthSize),
                  size >= (hevc ? 2 : 1), size <= payload.upperBound - start else { return false }
            let unit = start..<(start + size)
            switch (hevc, unitKind(at: start, hevc: hevc)) {
            case (true, 16...21): slices += 1
            case (false, 1), (false, 5):
                guard isIntra(unit) else { return false }
                slices += 1
            case (true, 0...31), (false, 2...4): return false
            case (true, 32...34), (false, 7...8):
                let repeated = format.parameterSets.contains { format.config[$0].elementsEqual(bytes[unit]) }
                guard repeated else { return false }
            default: break
            }
            offset = unit.upperBound
            count += 1
        }
        return slices > 0
    }

    /// Open-GOP H.264 keyframes use ordinary slices, so the unit type alone
    /// cannot tell them from frames that need others. The slice type can. It
    /// is the second number in the slice header.
    private func isIntra(_ unit: Range<Int>) -> Bool {
        var position = (unit.lowerBound + 1) * 8
        let end = unit.upperBound * 8
        guard golomb(at: &position, end: end) != nil, let kind = golomb(at: &position, end: end) else { return false }
        return kind == 2 || kind == 7
    }

    /// An Exp-Golomb number: some zeros, a one, then as many bits as zeros.
    private func golomb(at position: inout Int, end: Int) -> Int? {
        var zeros = 0
        while position < end, zeros < 32, bit(position) == 0 {
            zeros += 1
            position += 1
        }
        guard zeros < 32, position + zeros < end else { return nil }
        var value = 0
        for _ in 0...zeros {
            value = value << 1 | bit(position)
            position += 1
        }
        return value - 1
    }

    private func bit(_ index: Int) -> Int {
        let shift = 7 - index % 8
        return Int(bytes[index / 8] >> shift) & 1
    }
}

/// The part of VideoToolbox a thumbnail needs. Tests supply their own.
protocol SceneDecompressionSession: AnyObject {
    func decode(_ sample: CMSampleBuffer) -> CVPixelBuffer?
    func invalidate()
}

/// A session that may only use the media engine. FFmpeg already covers
/// software decoding, so VideoToolbox's own software decoder is never wanted.
final class MediaEngineSession: SceneDecompressionSession {
    private let session: VTDecompressionSession

    /// The media engine scales to the given size while it decodes, so a full
    /// 4K bitmap never exists and the CPU never touches the large picture.
    init?(_ description: CMVideoFormatDescription, width: Int, height: Int) {
        guard VTIsHardwareDecodeSupported(CMFormatDescriptionGetMediaSubType(description)) else { return nil }
        let decoder: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true
        ]
        let surface: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: description,
            decoderSpecification: decoder as CFDictionary, imageBufferAttributes: surface as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &created)
        guard status == noErr, let opened = created else { return nil }
        // Give way to the movie that is playing on the same engine.
        VTSessionSetProperty(opened, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanFalse)
        session = opened
    }

    func decode(_ sample: CMSampleBuffer) -> CVPixelBuffer? {
        let result = DecodedSurface()
        // Without the asynchronous flag the handler has finished before this
        // call returns. It is never called when the call itself fails.
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [], infoFlagsOut: nil,
            outputHandler: { status, info, surface, _, _ in
                // An interrupted decode can deliver a black picture.
                guard status == noErr, !info.contains(.frameDropped), !info.contains(.frameInterrupted) else { return }
                result.surface = surface
            })
        return status == noErr ? result.surface : nil
    }

    func invalidate() { VTDecompressionSessionInvalidate(session) }
}

/// Carries one surface out of a handler that may run on another thread.
private final class DecodedSurface: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: CVPixelBuffer?

    var surface: CVPixelBuffer? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Hover thumbnails from the Mac's media engine. Nil means "use FFmpeg". No
/// refusal is an error, because the software decoder reads every packet the
/// helper can send.
final class HardwareSceneDecoder: @unchecked Sendable {
    typealias Wait = @Sendable (Duration) async throws -> Void
    typealias MakeSession = @Sendable (CMVideoFormatDescription, _ width: Int, _ height: Int)
        -> (any SceneDecompressionSession)?

    /// A session holds reference pictures in media engine memory. Give them
    /// back once the pointer has been away from the timeline this long.
    static let idleLimit = Duration.seconds(10)

    private struct Active {
        let format: SceneMovieSample.Format
        let description: CMVideoFormatDescription
        let width: Int
        let height: Int
        let session: any SceneDecompressionSession
    }

    private let wait: Wait
    private let makeSession: MakeSession
    /// Guards everything below. The idle timer runs outside the owner's actor.
    private let lock = NSLock()
    private var active: Active?
    private var refused = Set<SceneMovieSample.Format>()
    private var expiry: Task<Void, Never>?
    private var uses: UInt64 = 0

    init(wait: @escaping Wait = { try await Task.sleep(for: $0) },
         makeSession: @escaping MakeSession = { MediaEngineSession($0, width: $1, height: $2) }) {
        self.wait = wait
        self.makeSession = makeSession
    }

    deinit {
        expiry?.cancel()
        active?.session.invalidate()
    }

    var holdsSession: Bool { lock.withLock { active != nil } }

    func decode(_ packet: Data) -> CGImage? {
        guard let sample = SceneMovieSample(packet), !sample.format.fitsThumbnail else { return nil }
        return lock.withLock { render(sample) }
    }

    /// Releases the session now, on teardown or memory pressure.
    func reset() {
        lock.withLock {
            uses &+= 1
            expiry?.cancel()
            clear()
        }
    }

    private func render(_ sample: SceneMovieSample) -> CGImage? {
        armExpiry()
        guard !refused.contains(sample.format) else { return nil }
        if active?.format != sample.format {
            release()
            active = prepare(sample.format)
        }
        guard let current = active, let buffer = sample.buffer(current.description),
              let surface = current.session.decode(buffer),
              let image = Self.image(surface, width: current.width, height: current.height) else {
            // FFmpeg keeps this movie until the decoder has been idle.
            // Trying again on every cue would only delay each thumbnail.
            release()
            refused.insert(sample.format)
            return nil
        }
        return image
    }

    private func prepare(_ format: SceneMovieSample.Format) -> Active? {
        guard let description = format.videoDescription() else { return nil }
        let shown = CMVideoFormatDescriptionGetPresentationDimensions(description, usePixelAspectRatio: true,
                                                                      useCleanAperture: false)
        guard let size = Self.fit(shown),
              let session = makeSession(description, size.width, size.height) else { return nil }
        return Active(format: format, description: description, width: size.width, height: size.height,
                      session: session)
    }

    private func armExpiry() {
        uses &+= 1
        expiry?.cancel()
        let turn = uses, pause = wait
        expiry = Task(priority: .utility) { [weak self] in
            do { try await pause(HardwareSceneDecoder.idleLimit) } catch { return }
            self?.expire(after: turn)
        }
    }

    /// A decode that arrived while the timer was ending keeps its session.
    private func expire(after turn: UInt64) {
        lock.withLock {
            guard uses == turn else { return }
            clear()
        }
    }

    private func clear() {
        expiry = nil
        refused.removeAll()
        release()
    }

    private func release() {
        active?.session.invalidate()
        active = nil
    }

    /// The same size the software decoder picks for the same picture.
    static func fit(_ shown: CGSize) -> (width: Int, height: Int)? {
        guard shown.width > 0, shown.height > 0, shown.width.isFinite, shown.height.isFinite else { return nil }
        let factor = min(320 / shown.width, 180 / shown.height)
        let width = Int(factor * shown.width + 0.5) & ~1
        let height = Int(factor * shown.height + 0.5) & ~1
        return (max(2, width), max(2, height))
    }

    /// Copies the picture out, so a cached thumbnail never keeps a surface.
    static func image(_ surface: CVPixelBuffer, width: Int, height: Int) -> CGImage? {
        var made: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(surface, options: nil, imageOut: &made) == noErr, let decoded = made,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: SceneFrameDecoder.outputStride, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                                        | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        // The software decoder labels the movie's own values as sRGB. Label
        // these the same way, so both decoders show the same colours.
        context.interpolationQuality = .medium
        context.draw(decoded.copy(colorSpace: space) ?? decoded, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
