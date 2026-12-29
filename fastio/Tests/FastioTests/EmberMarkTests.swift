import AppKit
import SwiftUI
import Testing
@testable import Fastio

struct EmberMarkTests {
    @Test func outlineFitsAndKeepsItsCutouts() {
        let glyph = EmberGlyph()
        #expect(glyph.path(in: .zero).isEmpty)
        // Test the actual navigation symbol, including a nonzero origin.
        let rect = CGRect(x: 5, y: 5, width: 20, height: 20)
        let path = glyph.path(in: rect)
        #expect(rect.contains(path.boundingRect))
        #expect(path.contains(CGPoint(x: 19, y: 9)))
        #expect(path.contains(CGPoint(x: 18, y: 15)))
        #expect(!path.contains(CGPoint(x: 19, y: 12)))
        #expect(!path.contains(CGPoint(x: 7.9, y: 21.7)))
        #expect(path.contains(CGPoint(x: 10, y: 19)))
    }

    @MainActor @Test func sidebarIsOneQuietShapeWithTransparentSurroundings() throws {
        let view = FastioMark(size: 20).frame(width: 30, height: 30)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        #expect(bitmap.pixelsWide == 60)
        #expect(bitmap.pixelsHigh == 60)
        var lit = 0
        var outside = 0
        var maxTint: CGFloat = 0
        var peakAlpha: CGFloat = 0
        for y in 0..<60 {
            for x in 0..<60 {
                let pixel = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                guard pixel.alphaComponent > 0.2 else { continue }
                lit += 1
                if !(10..<50).contains(x) || !(10..<50).contains(y) { outside += 1 }
                maxTint = max(maxTint, abs(pixel.redComponent - pixel.blueComponent))
                peakAlpha = max(peakAlpha, pixel.alphaComponent)
            }
        }
        #expect((400...900).contains(lit))
        #expect(outside == 0)
        #expect(maxTint < 0.1)
        let target: CGFloat = EnvironmentValues().colorSchemeContrast == .increased ? 1 : 0.8
        #expect(abs(peakAlpha - target) < 0.02)
    }

    @MainActor @Test func emberHasTwoBrightArmsAndADarkCounter() throws {
        for size in [16, 32, 64, 128, 256, 512, 1024] {
            let image = try #require(DockIconStyle.standard.raster(pixels: size))
            let bitmap = NSBitmapImageRep(cgImage: image)
            func sample(_ x: CGFloat, _ y: CGFloat) throws -> NSColor {
                let color = bitmap.colorAt(x: Int(x * CGFloat(size)), y: Int(y * CGFloat(size)))
                return try #require(color?.usingColorSpace(.sRGB))
            }
            for pixel in [try sample(0.68, 0.225), try sample(0.65, 0.47)] {
                #expect(pixel.redComponent > 0.6)
                #expect(pixel.redComponent > pixel.blueComponent + 0.4)
            }
            #expect(try sample(0.70, 0.37).redComponent < 0.35)
            #expect(try sample(0.80, 0.78).redComponent < 0.12)
        }
    }

    @MainActor @Test func iconHasOneOpaquePlateWithTransparentMargins() throws {
        for size in [16, 32, 64, 128, 256, 512, 1024] {
            let image = try #require(DockIconStyle.standard.raster(pixels: size))
            let bitmap = NSBitmapImageRep(cgImage: image)
            let middle = size / 2
            for i in stride(from: size / 8, through: size * 7 / 8, by: max(1, size / 32)) {
                #expect(bitmap.colorAt(x: middle, y: i)?.alphaComponent == 1)
                #expect(bitmap.colorAt(x: i, y: middle)?.alphaComponent == 1)
            }
            #expect(bitmap.colorAt(x: 0, y: 0)?.alphaComponent == 0)
            if size >= 32 {
                #expect(bitmap.colorAt(x: middle, y: 0)?.alphaComponent == 0)
                #expect(bitmap.colorAt(x: 0, y: middle)?.alphaComponent == 0)
            }
        }
    }
}
