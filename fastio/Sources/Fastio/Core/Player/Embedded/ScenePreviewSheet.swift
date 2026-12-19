import CoreGraphics
import Foundation
import ImageIO

struct ScenePreviewSidecar: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case bif, vtt }
    let kind: Kind
    let url: URL

    var sheet: ScenePreviewSheet? {
        guard ["http", "https"].contains(url.scheme ?? ""), url.host != nil,
              url.user == nil, url.password == nil else { return nil }
        let request = HTTP.request(url: url)
        return kind == .bif ? .bif(request) : .vtt(request)
    }
}

enum ScenePreviewSheet: Hashable, Sendable {
    case bif(URLRequest)
    case vtt(URLRequest)
    case jellyfin(URLRequest, Grid)

    struct Grid: Hashable, Sendable {
        let width: Int
        let height: Int
        let columns: Int
        let rows: Int
        let count: Int
        let intervalMS: Int

        init?(_ values: [String: Any]) {
            guard let width = values["Width"] as? Int, (16...1024).contains(width),
                  let height = values["Height"] as? Int, (9...1024).contains(height),
                  let columns = values["TileWidth"] as? Int, (1...24).contains(columns),
                  let rows = values["TileHeight"] as? Int, (1...24).contains(rows),
                  let count = values["ThumbnailCount"] as? Int, (1...100_000).contains(count),
                  let interval = values["Interval"] as? Int, (1...600_000).contains(interval) else { return nil }
            self.width = width
            self.height = height
            self.columns = columns
            self.rows = rows
            self.count = count
            intervalMS = interval
        }

        func tile(at time: Double) -> (index: Int, rect: CGRect) {
            let frame = min(count - 1, Int(time * 1000) / intervalMS)
            let cell = frame % (rows * columns)
            return (frame / (rows * columns), CGRect(x: cell % columns * width, y: cell / columns * height,
                                                    width: width, height: height))
        }
    }

    func image(at time: Double, read: (URLRequest, Int) async -> Data?) async -> CGImage? {
        switch self {
        case .bif(let request):
            guard let data = await read(request, 8 * 1024 * 1024),
                  let frame = Self.bifFrame(data, at: time) else { return nil }
            return UpNextStill.decode(frame)
        case .vtt(let request):
            guard let url = request.url, let index = await read(request, 256 * 1024),
                  let (sprite, rect) = Self.vttCue(index, at: time, base: url),
                  var parts = URLComponents(url: sprite, resolvingAgainstBaseURL: true) else { return nil }
            parts.fragment = nil
            guard let imageURL = parts.url else { return nil }
            var imageRequest = request
            imageRequest.url = imageURL
            guard let data = await read(imageRequest, 2 * 1024 * 1024) else { return nil }
            return Self.sprite(data, rect: rect)
        case .jellyfin(var request, let grid):
            let (index, rect) = grid.tile(at: time)
            guard let url = request.url,
                  var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            parts.path += "/\(grid.width)/\(index).jpg"
            request.url = parts.url
            guard let data = await read(request, 2 * 1024 * 1024) else { return nil }
            return Self.sprite(data, rect: rect)
        }
    }

    static func bifFrame(_ data: Data, at time: Double) -> Data? {
        guard data.count >= 72, data.prefix(8).elementsEqual([0x89, 0x42, 0x49, 0x46, 0x0D, 0x0A, 0x1A, 0x0A]) else {
            return nil
        }
        func word(_ offset: Int) -> Int {
            data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
        }
        let count = word(12)
        let interval = word(16)
        let tableEnd = 64 + (count + 1) * 8
        guard word(8) == 0, count > 0, tableEnd <= data.count else { return nil }
        let timeUnits = time * 1000 / Double(interval == 0 ? 1000 : interval)
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if Double(word(64 + mid * 8)) <= timeUnits { low = mid + 1 } else { high = mid }
        }
        let start = word(68 + max(0, low - 1) * 8)
        let end = word(76 + max(0, low - 1) * 8)
        guard start >= tableEnd, start < end, end <= data.count, end - start <= 512 * 1024 else { return nil }
        return data.subdata(in: start..<end)
    }

    static func vttCue(_ data: Data, at time: Double, base: URL) -> (URL, CGRect)? {
        guard let index = String(data: data, encoding: .utf8)?.replacingOccurrences(of: "\r\n", with: "\n"),
              index.hasPrefix("WEBVTT") || index.hasPrefix("\u{FEFF}WEBVTT") else { return nil }
        for block in index.components(separatedBy: "\n\n").dropFirst() {
            let lines = block.split(separator: "\n")
            guard let line = lines.firstIndex(where: { $0.contains(" --> ") }), line + 1 < lines.count else { continue }
            let times = lines[line].components(separatedBy: " --> ")
            guard times.count == 2, let start = timestamp(times[0]),
                  let right = times[1].split(whereSeparator: \.isWhitespace).first,
                  let end = timestamp(String(right)), start <= time, time < end else { continue }
            guard let url = URL(string: String(lines[line + 1]), relativeTo: base)?.absoluteURL,
                  url.scheme == base.scheme, url.host == base.host, url.port == base.port,
                  url.user == nil, url.password == nil, let fragment = url.fragment?.removingPercentEncoding,
                  fragment.hasPrefix("xywh=") else { return nil }
            let coordinates = fragment.dropFirst(5).split(separator: ",").compactMap { Int($0) }
            guard coordinates.count == 4, coordinates.allSatisfy({ (0...32768).contains($0) }),
                  coordinates[2] > 0, coordinates[3] > 0 else { return nil }
            return (url, CGRect(x: coordinates[0], y: coordinates[1], width: coordinates[2], height: coordinates[3]))
        }
        return nil
    }

    private static func timestamp(_ value: String) -> Double? {
        let parts = value.split(separator: ":").compactMap { Double($0) }
        guard (2...3).contains(parts.count), parts.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    private static func sprite(_ data: Data, rect: CGRect) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = size[kCGImagePropertyPixelWidth] as? Int, (1...8192).contains(w),
              let h = size[kCGImagePropertyPixelHeight] as? Int, (1...8192).contains(h),
              CGRect(x: 0, y: 0, width: w, height: h).contains(rect) else { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceThumbnailMaxPixelSize: 1600] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        let scaled = rect.applying(CGAffineTransform(scaleX: CGFloat(image.width) / CGFloat(w),
                                                    y: CGFloat(image.height) / CGFloat(h))).integral
        return image.cropping(to: scaled)
    }
}
