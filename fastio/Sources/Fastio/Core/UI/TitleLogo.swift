import SwiftUI
import CoreGraphics

// MARK: - Title logo
//
// Studio logos arrive with any amount of transparent padding and any colour.
// This trims the padding, so the visible letters line up with the facts and
// buttons below, and redraws near-black marks in ink so they read on dark art.

struct TitleLogo: View {
    let title: String
    let logo: String?
    var box: CGSize
    var titleSize: CGFloat = 46
    var alignment: Alignment = .bottomLeading
    var diskOnly = false
    @Environment(\.displayScale) private var displayScale
    @ObservedObject private var appearance = AppearanceStore.shared
    private var requestedLogo: String? { appearance.settings.titleDisplay.artwork(logo) }
    @State private var prepared: PreparedLogo?
    @State private var failed = false
    @State private var loadedURL: String?

    var body: some View {
        ZStack(alignment: alignment) {
            if let requestedLogo, loadedURL == requestedLogo, let prepared {
                let fitted = Self.fit(CGSize(width: prepared.image.width, height: prepared.image.height), in: box)
                Image(decorative: prepared.image, scale: 1)
                    .renderingMode(prepared.isDark ? .template : .original)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: fitted.width, height: fitted.height)
                    .foregroundStyle(Theme.ink)
                    .shadow(color: .black.opacity(0.45), radius: 12, y: 2)
                    .transition(.opacity)
            } else if requestedLogo == nil || failed {
                wordmark
            }
        }
        .frame(width: box.width, height: box.height, alignment: alignment)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isHeader)
        .task(id: requestedLogo) { await load(requestedLogo) }
    }

    private var wordmark: some View {
        Text(title)
            .jbs(titleSize, .bold)
            .tracking(-titleSize * 0.025)
            .lineSpacing(-2)
            .foregroundStyle(Theme.ink)
            .lineLimit(2)
            .minimumScaleFactor(0.55)
            .shadow(color: .black.opacity(0.4), radius: 12, y: 2)
    }

    private func load(_ logo: String?) async {
        guard let logo, !logo.isEmpty, let url = URL(string: logo) else {
            prepared = nil
            failed = true
            return
        }
        if loadedURL == logo, prepared != nil { return }
        prepared = nil
        failed = false
        let target = CGSize(width: box.width * 1.4, height: box.height)
        let source = if diskOnly {
            await ImagePipeline.shared.diskArtwork(for: url, targetSize: target, scale: displayScale)
        } else {
            await ImagePipeline.shared.imageBox(for: url, targetSize: target, scale: displayScale)
        }
        guard !Task.isCancelled else { return }
        guard let source else { failed = true; return }
        let result = await Task.detached(priority: .userInitiated) { Self.prepare(source.image) }.value
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            prepared = result
            failed = result == nil
            loadedURL = logo
        }
    }

    /// Very wide marks fill the width; compact ones are held by height, so every
    /// logo carries a similar optical weight.
    nonisolated static func fit(_ image: CGSize, in box: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0 else { return .zero }
        let ratio = image.width / image.height
        let area = box.width * box.height * 0.62
        var width = min(box.width, (area * ratio).squareRoot())
        var height = width / ratio
        if height > box.height { height = box.height; width = height * ratio }
        return CGSize(width: width, height: height)
    }

    struct PreparedLogo: @unchecked Sendable {
        let image: CGImage
        let isDark: Bool
    }

    nonisolated static func prepare(_ image: CGImage) -> PreparedLogo? {
        let width = image.width, height = image.height
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var minX = width, maxX = -1, minY = height, maxY = -1
        var luma = 0.0, weight = 0.0
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let alpha = bytes[i + 3]
                guard alpha > 24 else { continue }
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
                luma += 0.2126 * Double(bytes[i]) + 0.7152 * Double(bytes[i + 1]) + 0.0722 * Double(bytes[i + 2])
                weight += Double(alpha)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let rect = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        guard let drawn = context.makeImage(), let cropped = drawn.cropping(to: rect) else { return nil }
        // An opaque rectangle is a picture, not a mark; never flatten it.
        let coverage = weight / 255 / Double(rect.width * rect.height)
        return PreparedLogo(image: cropped, isDark: weight > 0 && luma / weight < 0.2 && coverage < 0.9)
    }
}
