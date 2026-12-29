import Foundation
import ImageIO

/// One integral pixel box for the CDN request, cache identity and decoder.
/// The source keeps its aspect ratio, including when a view crops off-center.
struct ArtworkTarget: Hashable, Sendable {
    let width: Int
    let height: Int

    init(size: CGSize, scale: CGFloat) {
        let factor = scale.isFinite && scale > 0 ? min(scale, 8) : 1
        func pixels(_ points: CGFloat) -> Int? {
            guard points.isFinite, points > 0 else { return nil }
            return Int(min(4096, max(1, (points * factor).rounded(.up))))
        }
        let w = pixels(size.width), h = pixels(size.height)
        // A missing axis means an unconstrained aspect, as in the old
        // longest-edge API. Only a genuinely unspecified size needs a default.
        let fallback = w ?? h ?? Int(min(4096, max(1, (1024 * factor).rounded(.up))))
        width = w ?? fallback
        height = h ?? fallback
    }

    var large: Bool { max(width, height) > 1024 }
    var key: String { "\(width)x\(height)" }

    /// ImageIO takes one maximum edge. Derive it from both dimensions before
    /// decoding so a tall poster in a narrow slot never expands to hero size.
    func maxPixel(for source: CGImageSource) -> Int {
        guard width != height else { return width }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int, w > 0,
              let h = properties[kCGImagePropertyPixelHeight] as? Int, h > 0 else { return min(width, height) }
        let rotated = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        let sourceWidth = Double(rotated ? h : w)
        let sourceHeight = Double(rotated ? w : h)
        let edge = max(sourceWidth, sourceHeight)
        let bound = min(Double(width) * edge / sourceWidth, Double(height) * edge / sourceHeight)
        return max(1, Int(min(edge, bound).rounded(.down)))
    }
}
