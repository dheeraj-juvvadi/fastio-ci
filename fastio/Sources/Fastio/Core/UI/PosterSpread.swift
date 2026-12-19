import SwiftUI
import CoreGraphics
import CoreImage

/// A tall poster composed for a 16:9 card. Its own colours fill the card edge to
/// edge (the poster beside its reflection, blurred, so the colour is continuous)
/// and the poster itself stands on the right, dissolving into that field. No
/// bars, and no crop through the middle.
///
/// Composed once off the main thread and cached: a row of these scrolls like a
/// row of ordinary pictures.
struct PosterSpread: View {
    let url: URL
    let width: CGFloat
    let height: CGFloat
    var onFailure: () -> Void = {}
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: displayScale).resizable().scaledToFill()
                    .transition(.opacity)
            } else if failed {
                LinearGradient(colors: [Theme.ink.opacity(0.2), Theme.ink.opacity(0.08)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            } else {
                HomeShimmer(corner: 0)
            }
        }
        .frame(width: width, height: height)
        .clipped()
        .task(id: url) {
            failed = false
            let pixels = CGSize(width: (width * displayScale).rounded(), height: (height * displayScale).rounded())
            let key = "\(url.absoluteString)|\(Int(pixels.width))x\(Int(pixels.height))" as NSString
            if let cached = Self.cache.object(forKey: key) { image = cached.image; return }
            let box = await ImagePipeline.shared.imageBox(
                for: url, targetSize: CGSize(width: width * 0.58, height: width * 0.87), scale: displayScale)
            guard !Task.isCancelled else { return }
            let composed = await Task.detached(priority: .userInitiated) {
                box.flatMap { Self.compose($0.image, size: pixels) }.map { CGImageBox($0) }
            }.value
            guard !Task.isCancelled else { return }
            guard let composed else { failed = true; onFailure(); return }
            Self.cache.setObject(composed, forKey: key)
            withAnimation(.easeOut(duration: 0.2)) { image = composed.image }
        }
    }

    private static let cache: NSCache<NSString, CGImageBox> = {
        let cache = NSCache<NSString, CGImageBox>()
        cache.countLimit = 60
        return cache
    }()

    /// Where the sharp poster starts, as a fraction of the card's width.
    nonisolated static let seam: CGFloat = 0.42

    nonisolated static func compose(_ poster: CGImage, size: CGSize) -> CGImage? {
        guard poster.width > 0, poster.height > 0, size.width >= 1, size.height >= 1 else { return nil }
        let space = CGColorSpaceCreateDeviceRGB()
        func canvas(_ size: CGSize) -> CGContext? {
            CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        // The slice of the poster the card shows: full width, weighted to the
        // upper third where faces and titles sit.
        let slotWidth = size.width * (1 - seam)
        let drawnHeight = slotWidth * CGFloat(poster.height) / CGFloat(poster.width)
        let overflow = max(0, drawnHeight - size.height)
        // Core Graphics counts up from the bottom.
        let posterRect = CGRect(x: size.width * seam, y: -overflow * 0.7, width: slotWidth,
                                height: max(drawnHeight, size.height))

        // Colour field at an eighth of the size; blur hides the rest.
        let small = CGSize(width: max(16, (size.width / 8).rounded()), height: max(9, (size.height / 8).rounded()))
        guard let field = canvas(small) else { return nil }
        let ratio = small.width / size.width
        let rect = posterRect.applying(CGAffineTransform(scaleX: ratio, y: ratio))
        // An opaque floor: the two halves meet on a fractional pixel.
        field.draw(poster, in: CGRect(origin: .zero, size: small))
        field.draw(poster, in: rect)
        field.saveGState()
        field.translateBy(x: rect.minX, y: 0)
        field.scaleBy(x: -1, y: 1)
        field.draw(poster, in: CGRect(x: 0, y: rect.minY, width: rect.width, height: rect.height))
        field.restoreGState()
        guard let flat = field.makeImage() else { return nil }
        let input = CIImage(cgImage: flat)
        let blurred = input.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": small.width * 0.07])
            .applyingFilter("CIColorControls", parameters: ["inputSaturation": 1.25, "inputBrightness": -0.03])
        guard let soft = CIContext(options: [.useSoftwareRenderer: true]).createCGImage(blurred, from: input.extent),
              let out = canvas(size), let layer = canvas(size) else { return nil }
        out.interpolationQuality = .high
        out.draw(soft, in: CGRect(origin: .zero, size: size))

        layer.interpolationQuality = .high
        layer.draw(poster, in: posterRect)
        layer.setBlendMode(.destinationIn)
        if let fade = CGGradient(colorsSpace: space, colors: [
            CGColor(red: 0, green: 0, blue: 0, alpha: 0), CGColor(red: 0, green: 0, blue: 0, alpha: 0.5),
            CGColor(red: 0, green: 0, blue: 0, alpha: 1)] as CFArray, locations: [0, 0.45, 1]) {
            layer.drawLinearGradient(fade, start: CGPoint(x: posterRect.minX, y: 0),
                                     end: CGPoint(x: posterRect.minX + slotWidth * 0.5, y: 0),
                                     options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        guard let sharp = layer.makeImage() else { return nil }
        out.draw(sharp, in: CGRect(origin: .zero, size: size))
        return out.makeImage()
    }
}
