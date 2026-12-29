// Desktop 0.1.45-beta small text styles, adapted by Fastio.
import AppKit
import SwiftUI

/// Desktop overrides the large type styles with JBS. The compact Material
/// styles use the system face, extra tracking and independent line heights.
/// Share those metrics between the SwiftUI cards and AppKit poster layers.
struct NuvioHomeType {
    let size: CGFloat
    let line: CGFloat
    let spacing: CGFloat

    static let title = Self(size: 14, line: 20, spacing: 0.1)
    static let episodeCode = Self(size: 10, line: 12, spacing: 0.5)
    static let episodeName = Self(size: 10, line: 16, spacing: 0.4)
    static let remaining = Self(size: 10, line: 16, spacing: 0.5)
    static let year = Self(size: 11, line: 16, spacing: 0.5)

    var tracking: CGFloat { spacing * 1.08 }
    func height(_ scale: CGFloat) -> CGFloat { line * 1.08 * scale }
    func font(scale: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size * 1.08 * scale, weight: weight)
    }
    func attributes(scale: CGFloat, color: NSColor) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: size * 1.08 * scale, weight: .medium),
         .kern: tracking * scale, .foregroundColor: color]
    }
}

extension Text {
    func homeLabel(_ role: NuvioHomeType, scale: CGFloat, weight: Font.Weight = .medium) -> some View {
        font(role.font(scale: scale, weight: weight))
            .tracking(role.tracking * scale)
            .lineLimit(1)
            .frame(height: role.height(scale))
    }
}
