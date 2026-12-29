import AppKit

extension SnapshotHarness.Coverage {
    /// A fully painted, opaque placeholder passes the canvas check. For the
    /// two offline catalog fixtures, sample the middle of every complete card
    /// in view. Ignore logos, episode badges, gutters and the partial next tile.
    @MainActor static func missingShelfArt(in root: NSView, bitmap: NSBitmapImageRep) -> [String] {
        guard let data = bitmap.bitmapData, bitmap.samplesPerPixel == 4, bitmap.bitsPerSample == 8,
              root.bounds.width > 0, !bitmap.isPlanar else { return ["unsupported format"] }
        let scale = CGFloat(bitmap.pixelsWide) / root.bounds.width
        let viewport = root.bounds.width - 76
        let inset = homeSectionHorizontalPadding(viewport)
        let wide = HomeSpotlightLayout(width: viewport, padding: inset, count: 7)
        let poster = CGSize(width: 168, height: 252)
        var queue = [root]
        var missing = [String]()
        var wideCount = 0, posterCount = 0
        while let view = queue.popLast() {
            queue += view.subviews
            guard let scroll = view as? NSScrollView, let document = scroll.documentView,
                  document.frame.width > scroll.contentSize.width + 1 else { continue }
            let row = root.convert(scroll.bounds, from: scroll)
            let native = (scroll as? HomePosterLane.Scroller)?.desktopSnapshotLayout
            let isWide = native == nil && abs(row.height - (wide.size.height + 40)) < 2
            let posterHeight = native?.metrics.laneHeight ?? (poster.height + 61)
            guard isWide || abs(row.height - posterHeight) < 3 else { continue }
            let size = isWide ? wide.size : (native?.metrics.size ?? poster)
            let gap = isWide ? HomeSpotlightLayout.gap : (native?.metrics.spacing ?? 18)
            let top = (root.isFlipped ? row.minY : root.bounds.maxY - row.maxY) + (native?.metrics.top ?? 20)
            let left = native.map { row.minX + $0.x } ?? (76 + inset)
            for column in 0..<(isWide ? 7 : (native?.count ?? 18)) {
                let x = left + CGFloat(column) * (size.width + gap)
                if native != nil && x < row.minX { continue }
                guard x + size.width <= root.bounds.maxX else { break }
                let region = CGRect(x: x + size.width * 0.23, y: top + size.height * 0.21,
                                    width: size.width * 0.54, height: size.height * 0.48)
                guard root.bounds.contains(region) else { continue }
                if isWide { wideCount += 1 } else { posterCount += 1 }
                let box = region.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
                if !hasArtworkTexture(bytes: UnsafePointer(data), width: bitmap.pixelsWide,
                    height: bitmap.pixelsHigh, bytesPerRow: bitmap.bytesPerRow,
                    alphaFirst: bitmap.bitmapFormat.contains(.alphaFirst), box: box) {
                    missing.append("\(isWide ? "wide" : "poster") \(column + 1) at y=\(Int(top))")
                }
            }
        }
        if wideCount == 0 { missing.append("wide row") }
        if posterCount == 0 { missing.append("poster row") }
        return missing
    }

    /// Check variation within the card rather than overall brightness. This
    /// keeps a dark still with real texture distinct from a flat placeholder.
    static func hasArtworkTexture(bytes: UnsafePointer<UInt8>, width: Int, height: Int,
                                  bytesPerRow: Int, alphaFirst: Bool, box: CGRect) -> Bool {
        guard width > 0, height > 0, bytesPerRow >= 4 * width, box.width >= 16, box.height >= 16,
              CGRect(x: 0, y: 0, width: width, height: height).contains(box) else { return false }
        var changes = 0
        for line in 0..<16 {
            let y = Int(box.minY) + (line * Int(box.height)) / 16
            let row = bytes + y * bytesPerRow + (alphaFirst ? 1 : 0)
            var previous = row + Int(box.minX) * 4
            for column in 1..<16 {
                let x = Int(box.minX) + (column * Int(box.width)) / 16
                let p = row + x * 4
                if (0..<3).contains(where: { abs(Int(p[$0]) - Int(previous[$0])) >= 14 }) {
                    changes += 1
                    if changes >= 8 { return true }
                }
                previous = p
            }
        }
        return false
    }
}
