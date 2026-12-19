import SwiftUI
import CoreText
import os

// MARK: - Theme (port of upstream core/ui/ThemeColors.kt + AppTheme presets)
//
// The palette is a 1:1 port of `ThemeColorPalette` from
// upstream/nuvio-src/composeApp/src/commonMain/kotlin/com/nuvio/app/core/ui/ThemeColors.kt.
// The active preset is Crimson (the app's default accent); the other presets
// are kept as a switchable enum so a settings screen can retint everything.

/// One `ThemeColorPalette(...)` entry from ThemeColors.kt.
struct NuvioPalette: Sendable, Equatable {
    var secondary: Color
    var secondaryVariant: Color
    var accentGradient: [Color]
    var nativeAccentHex: String
    var onSecondary: Color
    var onSecondaryVariant: Color
    var focusRing: Color
    var focusBackground: Color
    var background: Color
    var backgroundElevated: Color
    var backgroundCard: Color
}

enum ThemePreset: String, CaseIterable, Identifiable, Sendable {
    case gold, jade, roseGold, arcticBlue, graphite, crimson
    case ocean, violet, emerald, amber, rose, white

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gold: return "Gold"
        case .jade: return "Jade"
        case .roseGold: return "Rose Gold"
        case .arcticBlue: return "Arctic Blue"
        case .graphite: return "Graphite"
        case .crimson: return "Crimson"
        case .ocean: return "Ocean"
        case .violet: return "Violet"
        case .emerald: return "Emerald"
        case .amber: return "Amber"
        case .rose: return "Rose"
        case .white: return "White"
        }
    }

    /// Values copied verbatim from ThemeColors.kt.
    var palette: NuvioPalette {
        switch self {
        case .gold:
            return NuvioPalette(
                secondary: Color(hex: "E8A91C"), secondaryVariant: Color(hex: "9A6200"),
                accentGradient: ["8A5700", "E8A91C", "FFF1A8", "FFD45C", "9A6200"].map { Color(hex: $0) },
                nativeAccentHex: "#FFD45C", onSecondary: Color(hex: "111111"),
                onSecondaryVariant: .white, focusRing: Color(hex: "FFD45C"),
                focusBackground: Color(hex: "3D2D1A"), background: Color(hex: "0F0E0B"),
                backgroundElevated: Color(hex: "1D1A14"), backgroundCard: Color(hex: "262116"))
        case .jade:
            return NuvioPalette(
                secondary: Color(hex: "22D37C"), secondaryVariant: Color(hex: "0BBF9A"),
                accentGradient: ["7BF08D", "22D37C", "0BBF9A"].map { Color(hex: $0) },
                nativeAccentHex: "#7BF08D", onSecondary: Color(hex: "111111"),
                onSecondaryVariant: Color(hex: "111111"), focusRing: Color(hex: "7BF08D"),
                focusBackground: Color(hex: "153A2C"), background: Color(hex: "0B0F0D"),
                backgroundElevated: Color(hex: "141D18"), backgroundCard: Color(hex: "16251D"))
        case .roseGold:
            return NuvioPalette(
                secondary: Color(hex: "EC70A9"), secondaryVariant: Color(hex: "B75AFF"),
                accentGradient: ["B75AFF", "EC70A9", "FFB37A"].map { Color(hex: $0) },
                nativeAccentHex: "#FFB37A", onSecondary: Color(hex: "111111"),
                onSecondaryVariant: .white, focusRing: Color(hex: "FFB37A"),
                focusBackground: Color(hex: "442037"), background: Color(hex: "100C0F"),
                backgroundElevated: Color(hex: "1F161D"), backgroundCard: Color(hex: "281A24"))
        case .arcticBlue:
            return NuvioPalette(
                secondary: Color(hex: "3185F5"), secondaryVariant: Color(hex: "4D55E8"),
                accentGradient: ["4DE3FF", "3185F5", "4D55E8"].map { Color(hex: $0) },
                nativeAccentHex: "#4DE3FF", onSecondary: .white,
                onSecondaryVariant: .white, focusRing: Color(hex: "4DE3FF"),
                focusBackground: Color(hex: "172844"), background: Color(hex: "0B0E14"),
                backgroundElevated: Color(hex: "141A24"), backgroundCard: Color(hex: "161E2A"))
        case .graphite:
            return NuvioPalette(
                secondary: Color(hex: "AAB2BE"), secondaryVariant: Color(hex: "687381"),
                accentGradient: ["F3F5F7", "AAB2BE", "687381"].map { Color(hex: $0) },
                nativeAccentHex: "#F3F5F7", onSecondary: Color(hex: "111111"),
                onSecondaryVariant: .white, focusRing: Color(hex: "F3F5F7"),
                focusBackground: Color(hex: "30343A"), background: Color(hex: "0C0D0F"),
                backgroundElevated: Color(hex: "17191D"), backgroundCard: Color(hex: "20242A"))
        case .crimson:
            return NuvioPalette(
                secondary: Color(hex: "F04A2F"), secondaryVariant: Color(hex: "D9412A"),
                accentGradient: [Color(hex: "F04A2F")], nativeAccentHex: "#F04A2F",
                onSecondary: Color(hex: "FFF6F1"), onSecondaryVariant: Color(hex: "FFF6F1"),
                focusRing: Color(hex: "F1ECE4"), focusBackground: Color(hex: "1D1B19"),
                background: Color(hex: "0C0B0A"), backgroundElevated: Color(hex: "151412"),
                backgroundCard: Color(hex: "1D1B19"))
        case .ocean:
            return NuvioPalette(
                secondary: Color(hex: "1E88E5"), secondaryVariant: Color(hex: "1565C0"),
                accentGradient: [Color(hex: "1E88E5")], nativeAccentHex: "#1E88E5",
                onSecondary: .white, onSecondaryVariant: .white, focusRing: Color(hex: "42A5F5"),
                focusBackground: Color(hex: "1A2D3D"), background: Color(hex: "0D0D0F"),
                backgroundElevated: Color(hex: "1A1A1E"), backgroundCard: Color(hex: "1A1F24"))
        case .violet:
            return NuvioPalette(
                secondary: Color(hex: "8E24AA"), secondaryVariant: Color(hex: "6A1B9A"),
                accentGradient: [Color(hex: "8E24AA")], nativeAccentHex: "#8E24AA",
                onSecondary: .white, onSecondaryVariant: .white, focusRing: Color(hex: "AB47BC"),
                focusBackground: Color(hex: "2D1A3D"), background: Color(hex: "0D0D0F"),
                backgroundElevated: Color(hex: "1A1A1E"), backgroundCard: Color(hex: "1F1A24"))
        case .emerald:
            return NuvioPalette(
                secondary: Color(hex: "43A047"), secondaryVariant: Color(hex: "2E7D32"),
                accentGradient: [Color(hex: "43A047")], nativeAccentHex: "#43A047",
                onSecondary: .white, onSecondaryVariant: .white, focusRing: Color(hex: "66BB6A"),
                focusBackground: Color(hex: "1A3D1E"), background: Color(hex: "0D0D0D"),
                backgroundElevated: Color(hex: "1A1A1A"), backgroundCard: Color(hex: "1A241A"))
        case .amber:
            return NuvioPalette(
                secondary: Color(hex: "FB8C00"), secondaryVariant: Color(hex: "EF6C00"),
                accentGradient: [Color(hex: "FB8C00")], nativeAccentHex: "#FB8C00",
                onSecondary: .white, onSecondaryVariant: .white, focusRing: Color(hex: "FFA726"),
                focusBackground: Color(hex: "3D2D1A"), background: Color(hex: "0F0D0D"),
                backgroundElevated: Color(hex: "1E1A1A"), backgroundCard: Color(hex: "24201A"))
        case .rose:
            return NuvioPalette(
                secondary: Color(hex: "D81B60"), secondaryVariant: Color(hex: "C2185B"),
                accentGradient: [Color(hex: "D81B60")], nativeAccentHex: "#D81B60",
                onSecondary: .white, onSecondaryVariant: .white, focusRing: Color(hex: "EC407A"),
                focusBackground: Color(hex: "3D1A2D"), background: Color(hex: "0D0D0D"),
                backgroundElevated: Color(hex: "1A1A1A"), backgroundCard: Color(hex: "241A1F"))
        case .white:
            return NuvioPalette(
                secondary: Color(hex: "F5F5F5"), secondaryVariant: Color(hex: "E0E0E0"),
                accentGradient: [Color(hex: "F5F5F5")], nativeAccentHex: "#F5F5F5",
                onSecondary: Color(hex: "111111"), onSecondaryVariant: Color(hex: "111111"),
                focusRing: .white, focusBackground: Color(hex: "303030"),
                background: Color(hex: "0D0D0D"), backgroundElevated: Color(hex: "1A1A1A"),
                backgroundCard: Color(hex: "222222"))
        }
    }
}

// MARK: - Semantic theme

enum Theme {
    /// Home v2 keeps one canvas on every screen; the AMOLED switch no longer
    /// changes it (the warm near-black is the brand).
    static var amoledEnabled = true
    /// Construct colours when the profile's appearance changes. Repeated
    /// reads while laying out a poster wall share the same immutable values.
    struct Selection: Sendable {
        let preset: ThemePreset
        let accents: [String]
        let palette: NuvioPalette

        init(preset: ThemePreset, accents: [String]) {
            self.preset = preset
            self.accents = accents
            var colors = preset.palette
            if !accents.isEmpty {
                let gradient = accents.map { Color(hex: $0) }
                colors.accentGradient = gradient
                colors.secondary = gradient[gradient.count / 2]
                colors.secondaryVariant = gradient[0]
                colors.nativeAccentHex = "#" + accents[accents.count / 2]
            }
            palette = colors
        }

        var lamp: Color { accents.isEmpty ? Theme.defaultLamp : palette.secondary }
    }

    private static let selected = OSAllocatedUnfairLock(initialState: Selection(preset: .crimson, accents: []))
    static func apply(preset: ThemePreset, accents: [String]) {
        selected.withLock { current in
            guard current.preset != preset || current.accents != accents else { return }
            current = Selection(preset: preset, accents: accents)
        }
    }
    static var palette: NuvioPalette { selected.withLock { $0.palette } }
    static var accentFill: LinearGradient {
        LinearGradient(colors: palette.accentGradient, startPoint: .leading, endPoint: .trailing)
    }

    // MARK: Home v2 tokens (docs/design/home-v2.md · Tokens)

    static let canvas = Color(hex: "0C0B0A")
    static let surface = Color(hex: "151412")
    static let raised = Color(hex: "1D1B19")
    static let raised2 = Color(hex: "26241F")
    static let line = Color.clear
    static let fill = Color.white.opacity(0.06)
    static let fill2 = Color.white.opacity(0.10)
    static let glass = canvas.opacity(0.60)
    static let ink = Color(hex: "F1ECE4")
    static let ink2 = Color(hex: "ABA59B")
    static let ink3 = Color(hex: "6F6A62")
    private static let defaultLamp = Color(hex: "F04A2F")
    static var lamp: Color { selected.withLock { $0.lamp } }
    static let lampInk = Color(hex: "FFF6F1")
    static let ok = Color(hex: "7FB98A")
    static let warn = Color(hex: "E3A953")
    static let lampHover = Color(hex: "F35C43")
    static let lampPressed = Color(hex: "D9412A")
    static let numeralOutline = Color(hex: "48443E")

    static var background: Color { canvas }
    static var backgroundElevated: Color { surface }
    static var backgroundCard: Color { raised }
    static var border: Color { line }

    static var textPrimary: Color { ink }
    static var textSecondary: Color { ink2 }
    static var textTertiary: Color { ink3 }

    static let onSecondary = Color(hex: "111111")

    /// Crimson accent — `val Crimson` secondary.
    static var accent: Color { palette.secondary }
    static var accentVariant: Color { palette.secondaryVariant }
    static var focusRing: Color { ink }
    static var focusBackground: Color { palette.focusBackground }

    static let error = Color(hex: "E53935")
    static var success: Color { ok }
}

// MARK: - Radii

enum Radius {
    static let artwork: CGFloat = 10
    static let panel: CGFloat = 16
    static let hero: CGFloat = 28
    static let card: CGFloat = 12
    static let pill: CGFloat = 40
}

enum FFont {
    static let display = Font.jbs(44, .bold)
    static let page = Font.jbs(30, .bold)
    static let section = Font.jbs(20, .semibold)
    static let body = Font.jbs(13)
    static let caption = Font.jbs(12)
    static let displayLineHeight: CGFloat = 48
    static let pageLineHeight: CGFloat = 36
    static let sectionLineHeight: CGFloat = 24
    static let bodyLineHeight: CGFloat = 18
    static let captionLineHeight: CGFloat = 16
}

// MARK: - Colour hex helper

extension Color {
    /// Parses "#RRGGBB" / "RRGGBB" / "#AARRGGBB" (falls back to black).
    init(hex: String) {
        var value = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") { value.removeFirst() }
        guard let int = UInt64(value, radix: 16) else {
            self = .black
            return
        }
        let r, g, b, a: Double
        switch value.count {
        case 8:
            a = Double((int >> 24) & 0xFF) / 255
            r = Double((int >> 16) & 0xFF) / 255
            g = Double((int >> 8) & 0xFF) / 255
            b = Double(int & 0xFF) / 255
        default:
            a = 1
            r = Double((int >> 16) & 0xFF) / 255
            g = Double((int >> 8) & 0xFF) / 255
            b = Double(int & 0xFF) / 255
        }
        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

// MARK: - JetBrains Sans

enum JBSWeight {
    case regular, semibold, bold

    var system: Font.Weight {
        switch self {
        case .regular: return .regular
        case .semibold: return .semibold
        case .bold: return .bold
        }
    }

    var postScriptName: String {
        switch self {
        case .regular: return "JetBrainsSans-Regular"
        case .semibold: return "JetBrainsSans-SemiBold"
        case .bold: return "JetBrainsSans-Bold"
        }
    }
}

extension Font {
    static func jbs(_ size: CGFloat, _ weight: JBSWeight = .regular) -> Font {
        .system(size: size, weight: weight.system)
    }
}

extension View {
    func jbs(_ size: CGFloat, _ weight: JBSWeight = .regular) -> some View {
        font(.jbs(size, weight))
    }
}

enum FontRegistrar {
    private static var registered = false

    /// Registers the three bundled JetBrains Sans faces with CoreText.
    static func registerBundledFonts() {
        guard !registered else { return }
        registered = true
        let names = ["JetBrainsSans-Regular", "JetBrainsSans-SemiBold", "JetBrainsSans-Bold"]
        for name in names {
            guard let url = Self.bundledResourceURL(name, ext: "ttf") else { continue }
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    /// Resolves a bundled resource without touching `Bundle.module`, which traps
    /// when the SwiftPM resource bundle is absent from the assembled .app.
    static func bundledResourceURL(_ name: String, ext: String) -> URL? {
        let bundleName = "fastio_Fastio.bundle"
        var bases: [URL] = []
        if let r = Bundle.main.resourceURL { bases.append(r) }
        bases.append(Bundle.main.bundleURL)
        if let exe = Bundle.main.executableURL?.deletingLastPathComponent() { bases.append(exe) }
        if let e = Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent() {
            bases.append(e.appendingPathComponent("Resources"))
        }
        for base in bases {
            if let bundle = Bundle(url: base.appendingPathComponent(bundleName)) {
                if ext == "ttf", let font = bundle.url(forResource: name, withExtension: ext, subdirectory: "Fonts") {
                    return font
                }
                if let url = bundle.url(forResource: name, withExtension: ext) { return url }
            }
            let direct = base.appendingPathComponent(name).appendingPathExtension(ext)
            if FileManager.default.fileExists(atPath: direct.path) { return direct }
        }
        return nil
    }
}
