import Accelerate
import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// A large, opaque backdrop that already fits its destination needs no
/// thumbnail transform. Decode once into display-order pixels whose lifetime
/// follows the last Core Graphics reader, including in-flight presentations.
enum NativeSizeArtwork {
    static func decode(_ source: CGImageSource, maxPixel: CGFloat) -> CGImage? {
        guard maxPixel >= 1024, !Task.isCancelled,
              let type = CGImageSourceGetType(source) as String?,
              type == "public.png" || type == "public.jpeg",
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }

        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...4096).contains(width), (1...4096).contains(height),
              CGFloat(max(width, height)) <= maxPixel,
              properties[kCGImagePropertyDepth] as? Int == 8,
              properties[kCGImagePropertyHasAlpha] as? Bool != true,
              properties[kCGImagePropertyOrientation] == nil ||
                properties[kCGImagePropertyOrientation] as? Int == 1 else { return nil }

        // Check both axes before doing arithmetic or asking for a full decode.
        let rowBytes = (width * 4 + 63) & ~63
        let size = rowBytes * height
        guard (4 * 1024 * 1024...8 * 1024 * 1024).contains(size),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              image.width == width, image.height == height, image.bitsPerComponent == 8,
              image.alphaInfo == .none || image.alphaInfo == .noneSkipFirst || image.alphaInfo == .noneSkipLast,
              !image.isMask, image.decode == nil, image.contentHeadroom <= 1,
              let space = image.colorSpace, space.model == .rgb,
              !space.isWideGamutRGB, !CGColorSpaceUsesExtendedRange(space) else { return nil }
        defer { CGImageSourceRemoveCacheAtIndex(source, 0) }

        let layout: CGBitmapInfo = [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)]
        guard var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space,
                                                bitmapInfo: layout, renderingIntent: image.renderingIntent),
              !Task.isCancelled,
              let storage = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              storage != MAP_FAILED else { return nil }

        // Keep the original mapping for cleanup. vImage can clear the buffer
        // pointer on failure. Ownership transfers only on provider creation.
        var buffer = vImage_Buffer(data: storage, height: vImagePixelCount(height),
                                   width: vImagePixelCount(width), rowBytes: rowBytes)
        let result = vImageBuffer_InitWithCGImage(&buffer, &format, nil, image, vImage_Flags(kvImageNoAllocate))
        guard result == kvImageNoError, !Task.isCancelled,
              let provider = CGDataProvider(dataInfo: nil, data: storage, size: size, releaseData: { _, data, count in
                  _ = munmap(UnsafeMutableRawPointer(mutating: data), count)
              }) else {
            _ = munmap(storage, size)
            return nil
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: space, bitmapInfo: layout, provider: provider, decode: nil,
                       shouldInterpolate: image.shouldInterpolate, intent: image.renderingIntent)
    }
}
