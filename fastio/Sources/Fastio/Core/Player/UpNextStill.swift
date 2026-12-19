import CoreGraphics
import Foundation
import ImageIO

enum UpNextStill {
    static let radiusShare: CGFloat = 10.0 / 160.0

    static func decode(_ data: Data) -> CGImage? {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 1280] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }
}

extension UpNextStill {
    /// Exact OSD pixels requested by the current episode. The card is 160×90
    /// at normal scale and the OSC caps its scale at 4×.
    struct Request: Equatable, Sendable {
        let width: Int
        let height: Int

        init?(_ value: String?, session: UUID) {
            guard let value, value.utf8.count < 64 else { return nil }
            let fields = value.split(separator: "|", omittingEmptySubsequences: false)
            guard fields.count == 2, fields[1] == session.uuidString else { return nil }
            let size = fields[0].split(separator: "x", omittingEmptySubsequences: false)
            guard size.count == 2, let width = Int(size[0]), let height = Int(size[1]),
                  (16...640).contains(width), (9...360).contains(height),
                  abs(width * 9 - height * 16) <= 13 else { return nil }
            self.width = width
            self.height = height
        }
    }

    /// Own exactly one temporary bitmap per playback session. Releasing a
    /// cancelled or superseded result also removes its private file.
    final class Bitmap: Sendable {
        let file: URL
        let size: Request

        init?(image: CGImage, size: Request) {
            guard let pixels = ScenePreview.bitmap(image, width: size.width, height: size.height, single: true),
                  !Task.isCancelled else { return nil }
            self.size = size
            file = FileManager.default.temporaryDirectory.appendingPathComponent("fastio-next-\(UUID()).bgra")
            guard FileManager.default.createFile(atPath: file.path, contents: pixels,
                                                 attributes: [.posixPermissions: 0o600]) else { return nil }
        }

        deinit { try? FileManager.default.removeItem(at: file) }
    }

    /// The artwork loader normally rewrites provider image sizes. Probe the
    /// encoded disk tier for the episode first and the show poster second.
    /// No network load, media seek, or extra preview decoder is involved.
    static func cachedImage(links: [String?], size: Request, pipeline: ImagePipeline) async -> CGImage? {
        let target = CGSize(width: size.width, height: size.height)
        var checked = Set<URL>()
        for link in links {
            guard let link, let url = URL(string: link), url.scheme == "https" || url.scheme == "http" else { continue }
            // Cover the TMDB still/poster ladder and MetaHub size buckets.
            let candidates = [url] + [342, 780, 300, 500, 185, 154, 92, 1280, 1700].map {
                ImageURLSizer.rewrite(url: url, pixelWidth: CGFloat($0))
            }
            for candidate in candidates where checked.insert(candidate).inserted {
                guard !Task.isCancelled else { return nil }
                if let box = await pipeline.diskArtwork(for: candidate, targetSize: target, scale: 1) {
                    return box.image
                }
            }
        }
        return nil
    }

    @MainActor
    final class Card {
        private var task: Task<Void, Never>?
        private var bitmap: Bitmap?
        private var pending: Request?

        func payload(_ metadata: String) -> String {
            guard !metadata.isEmpty, let bitmap else { return metadata }
            return metadata + "\n\(bitmap.file.path)\n\(bitmap.size.width)\n\(bitmap.size.height)"
        }

        func request(_ value: String?, session: UUID, plan: NextEpisodePlan?,
                     pipeline: ImagePipeline = .shared, ready: @escaping @MainActor () -> Void) {
            guard let plan, let size = Request(value, session: session), pending != size else { return }
            task?.cancel()
            pending = nil
            if bitmap?.size == size { ready(); return }
            pending = size
            let links = [plan.video.thumbnail, plan.poster]
            task = Task { [weak self] in
                let next = await Self.render(links, size: size, pipeline: pipeline)
                guard let self, !Task.isCancelled, self.pending == size else { return }
                self.pending = nil
                self.task = nil
                self.bitmap = next
                if next != nil { ready() }
            }
        }

        private nonisolated static func render(_ links: [String?], size: Request, pipeline: ImagePipeline) async -> Bitmap? {
            guard let image = await UpNextStill.cachedImage(links: links, size: size, pipeline: pipeline),
                  !Task.isCancelled else { return nil }
            return Bitmap(image: image, size: size)
        }

        func clear() {
            task?.cancel()
            task = nil
            pending = nil
            bitmap = nil
        }

        deinit { task?.cancel() }
    }
}
