import AppKit
import SwiftUI

public enum DockIconStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard, midnight, amber, jade
    public var id: Self { self }
    var title: String { self == .standard ? "App default" : rawValue.capitalized }
    private var background: [Color] {
        switch self {
        case .standard, .midnight: [.init(hex: "373A44"), .init(hex: "13141B")]
        case .amber: [.init(hex: "92673A"), .init(hex: "523119")]
        case .jade: [.init(hex: "417F73"), .init(hex: "1A443D")]
        }
    }
    @MainActor func apply() {
        if self == .standard {
            NSApp.applicationIconImage = nil
            return
        }
        let tile = ZStack {
            RoundedRectangle(cornerRadius: 100, style: .continuous)
                .fill(LinearGradient(colors: background, startPoint: .topLeading, endPoint: .bottomTrailing))
                .padding(20)
            FastioMark(size: 310)
        }.frame(width: 512, height: 512)
        NSApp.applicationIconImage = ImageRenderer(content: tile).nsImage
    }
}
