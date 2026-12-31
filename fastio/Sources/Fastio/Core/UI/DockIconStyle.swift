import AppKit
import ImageIO
import SwiftUI

public enum DockIconStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard, midnight, amber, jade
    public var id: Self { self }
    var title: String { self == .standard ? "App default" : rawValue.capitalized }
    private var background: [Color] {
        switch self {
        case .standard: [.init(hex: "231813"), .init(hex: "0C0B0A")]
        case .midnight: [.init(hex: "373A44"), .init(hex: "13141B")]
        case .amber: [.init(hex: "92673A"), .init(hex: "523119")]
        case .jade: [.init(hex: "417F73"), .init(hex: "1A443D")]
        }
    }
    @MainActor func apply() {
        // Reset to the bundled icon, even before Launch Services refreshes
        // the icon it cached for an earlier installation.
        if self == .standard, let url = Bundle.main.url(forResource: "Fastio", withExtension: "icns"),
           let icon = NSImage(contentsOf: url), icon.isValid {
            NSApp.applicationIconImage = icon
            return
        }
        if let image = raster(pixels: 1024) {
            NSApp.applicationIconImage = NSImage(cgImage: image, size: NSSize(width: 512, height: 512))
        }
    }

    /// Installed apps use Fastio.icns. The iconset exporter and unbundled builds
    /// sample the original PNG once per size, never a previously scaled image.
    @MainActor func raster(pixels: Int) -> CGImage? {
        guard pixels > 0, pixels <= 1024 else { return nil }
        let plate = RoundedRectangle(cornerRadius: 100, style: .continuous)
        let tile = ZStack {
            if self == .standard, let artwork = Self.ember(pixels: pixels) {
                // The master has slight transparency inside the tile. Finder
                // otherwise scales it down and adds a second plate behind it.
                Image(decorative: artwork, scale: 1)
                    .resizable()
                    .background(Color.black)
                    .mask { plate.padding(20) }
            } else {
                plate.fill(LinearGradient(colors: background, startPoint: .topLeading, endPoint: .bottomTrailing))
                    .padding(20)
                if self == .standard {
                    // Source-only bundles omit the painted master. Keep Ember's
                    // colours independent of the UI and its fork clear at 16 px.
                    EmberGlyph()
                        .fill(LinearGradient(colors: [Color(hex: "FF842E"), Color(hex: "F04A2F")],
                                             startPoint: .topTrailing, endPoint: .bottomLeading))
                        .frame(width: 384, height: 384)
                        .offset(x: 20, y: -20)
                } else {
                    EmberGlyph()
                        .fill(Theme.ink)
                        .frame(width: 352, height: 352)
                }
            }
        }.frame(width: 512, height: 512)
        let renderer = ImageRenderer(content: tile)
        renderer.scale = CGFloat(pixels) / 512
        return renderer.cgImage
    }

    private static func ember(pixels: Int) -> CGImage? {
        guard let url = FontRegistrar.bundledResourceURL("fastio-ember", ext: "png", subdirectory: "Marks"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
