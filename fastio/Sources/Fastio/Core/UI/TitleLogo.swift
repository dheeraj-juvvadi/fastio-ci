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
    @VisibleArtworkRevision private var revision
    @Environment(\.displayScale) private var displayScale
    @Environment(\.motionPolicy) private var motion
    @ObservedObject private var appearance = AppearanceStore.shared
    private var requestedLogo: String? { appearance.settings.titleDisplay.artwork(logo) }
    @State private var prepared: PreparedLogo?
    @State private var loaded: DirectArtworkRequest?

    var body: some View {
        let request = DirectArtworkRequest(requestedLogo.flatMap(URL.init(string:)), revision: revision, diskOnly: diskOnly)
        ZStack(alignment: alignment) {
            if let request, loaded == request, let prepared {
                let fitted = Self.fit(CGSize(width: prepared.image.width, height: prepared.image.height), in: box)
                Image(decorative: prepared.image, scale: 1)
                    .renderingMode(prepared.isDark ? .template : .original)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: fitted.width, height: fitted.height)
                    .foregroundStyle(Theme.ink)
                    .shadow(color: .black.opacity(0.45), radius: 12, y: 2)
                    .transition(.opacity)
            } else if request == nil || loaded == request {
                wordmark
            }
        }
        .frame(width: box.width, height: box.height, alignment: alignment)
        .animation(prepared == nil ? nil : motion.fade(0.16), value: loaded)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isHeader)
        .task(id: request) {
            guard !Task.isCancelled else { return }
            guard let request else { release(); return }
            await load(request)
        }
        .onDisappear(perform: release)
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

    private func release() {
        if prepared != nil { prepared = nil }
    }

    private func load(_ request: DirectArtworkRequest) async {
        guard request.isCurrent else { return }
        if loaded == request, prepared != nil { return }
        release()
        let target = CGSize(width: box.width * 1.4, height: box.height)
        let source = if request.diskOnly {
            await ImagePipeline.shared.diskArtwork(for: request.url, targetSize: target, scale: displayScale)
        } else {
            await ImagePipeline.shared.imageBox(for: request.url, targetSize: target, scale: displayScale)
        }
        guard request.isCurrent else { return }
        guard let source else { loaded = request; return }
        let result = await Self.prepareForDisplay(source)
        guard request.isCurrent else { return }
        prepared = result
        loaded = request
    }

    nonisolated static func prepareForDisplay(_ source: CGImageBox) async -> PreparedLogo? {
        let worker = Task.detached(priority: .userInitiated) {
            autoreleasepool { Self.prepare(source.image) }
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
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
        guard !Task.isCancelled, width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var minX = width, maxX = -1, minY = height, maxY = -1
        var luma = 0.0, weight = 0.0
        for y in 0..<height {
            if y & 31 == 0, Task.isCancelled { return nil }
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
        guard !Task.isCancelled, maxX >= minX, maxY >= minY else { return nil }
        let trimmedWidth = maxX - minX + 1, trimmedHeight = maxY - minY + 1
        let result: CGContext
        if trimmedWidth == width, trimmedHeight == height {
            result = context
        } else {
            // A cropped subimage can keep the full transparent canvas alive.
            // Copy only the used pixel rows, without resampling or re-tinting.
            let stride = trimmedWidth * 4
            guard let small = CGContext(data: nil, width: trimmedWidth, height: trimmedHeight, bitsPerComponent: 8,
                                        bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let destination = small.data else { return nil }
            for y in 0..<trimmedHeight {
                let start = ((y + minY) * width + minX) * 4
                destination.advanced(by: y * stride).copyMemory(from: data.advanced(by: start), byteCount: stride)
            }
            result = small
        }
        guard let cropped = result.makeImage() else { return nil }
        // An opaque rectangle is a picture, not a mark; never flatten it.
        let coverage = weight / 255 / Double(trimmedWidth * trimmedHeight)
        return PreparedLogo(image: cropped, isDark: weight > 0 && luma / weight < 0.2 && coverage < 0.9)
    }
}
