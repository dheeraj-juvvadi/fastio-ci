// Nuvio Desktop 0.1.44-beta, GPL-3.0. Modified by Fastio, 2026-12-21.
// See fastio/Notices/NuvioDesktop. Based on ThemeSettingsRepository.kt,
// ThemeColors.kt, CustomThemePalette.kt, Theme.kt and Tokens.kt.
import SwiftUI

public enum InterfaceTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case nuvio, fastio

    public var id: String { rawValue }
    public var displayName: String { self == .nuvio ? "Nuvio" : "Fastio" }
}

public enum DesktopNavigationLayout: String, CaseIterable, Codable, Identifiable, Sendable {
    case sidebar, topBar

    public var id: String { rawValue }
    public var displayName: String { self == .sidebar ? "Sidebar" : "Top bar" }
}

/// Desktop scopes its accent per profile, and its window preferences per app.
/// Fastio's existing appearance keys stay independent for a reversible switch.
struct NuvioPreferences: Codable, Hashable, Sendable {
    struct Accent: Codable, Hashable, Sendable {
        var preset = "white"
        var customColors: [String]?
    }

    var profiles: [String: Accent] = [:]
    // Dheeraj’s requested black launch default overrides Desktop’s grey.
    var amoled = true
    var navStyle = "adaptive"
    var glow = true
    var extraColors = false

    enum CodingKeys: CodingKey { case profiles, amoled, navStyle, glow, extraColors }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        profiles = (try? c.decode([String: Accent].self, forKey: .profiles)) ?? [:]
        amoled = (try? c.decode(Bool.self, forKey: .amoled)) ?? true
        navStyle = (try? c.decode(String.self, forKey: .navStyle)) ?? "adaptive"
        glow = (try? c.decode(Bool.self, forKey: .glow)) ?? true
        extraColors = (try? c.decode(Bool.self, forKey: .extraColors)) ?? false
    }
}

extension AppearanceSettings {
    private var nuvioAccent: NuvioPreferences.Accent {
        get { nuvio.profiles[appearanceProfileID?.uuidString ?? "default"] ?? .init() }
        set { nuvio.profiles[appearanceProfileID?.uuidString ?? "default"] = newValue }
    }

    public var activeThemePreset: String {
        get { interfaceTheme == .nuvio ? nuvioAccent.preset : themePreset }
        set {
            if interfaceTheme == .nuvio {
                nuvioAccent.preset = newValue
                if ThemePreset.desktopOrder.dropFirst(7).contains(where: { $0.rawValue == newValue }) { nuvio.extraColors = true }
            }
            else { themePreset = newValue }
        }
    }

    public var activeCustomAccentColors: [String]? {
        get { interfaceTheme == .nuvio ? nuvioAccent.customColors : customAccentColors }
        set {
            if interfaceTheme == .nuvio { nuvioAccent.customColors = newValue }
            else { customAccentColors = newValue }
        }
    }

    public var activeAMOLED: Bool {
        get { interfaceTheme == .nuvio ? nuvio.amoled : amoledEnabled }
        set {
            if interfaceTheme == .nuvio { nuvio.amoled = newValue }
            else { amoledEnabled = newValue }
        }
    }

    public var activeNavBarStyle: NavBarStyle {
        get { NavBarStyle(rawValue: interfaceTheme == .nuvio ? nuvio.navStyle : navBarStyle) ?? .adaptive }
        set {
            if interfaceTheme == .fastio { navBarStyle = newValue.rawValue }
            else if newValue == .topBar { desktopNavigationLayout = .topBar }
            else { nuvio.navStyle = newValue.rawValue }
        }
    }

    public var activeNavBarGlow: Bool {
        get { interfaceTheme == .nuvio ? nuvio.glow : navBarGlowEnabled }
        set {
            if interfaceTheme == .nuvio { nuvio.glow = newValue }
            else { navBarGlowEnabled = newValue }
        }
    }

    var themeSelection: Theme.Selection {
        let colors = activeThemePreset == "custom" ? CustomThemeColors.validated(activeCustomAccentColors ?? []) : []
        let fallback: ThemePreset = interfaceTheme == .nuvio ? .white : .crimson
        return Theme.Selection(preset: ThemePreset(rawValue: activeThemePreset) ?? fallback, accents: colors,
                               interface: interfaceTheme, amoled: activeAMOLED)
    }
}

extension ThemePreset {
    /// The other presets already match ThemeColors.kt in the original port.
    var desktopPalette: NuvioPalette {
        guard self == .crimson else { return palette }
        return NuvioPalette(
            secondary: Color(hex: "E53935"), secondaryVariant: Color(hex: "C62828"),
            accentGradient: [Color(hex: "E53935")], nativeAccentHex: "#E53935",
            onSecondary: .white, onSecondaryVariant: .white,
            focusRing: Color(hex: "FF5252"), focusBackground: Color(hex: "3D1A1A"),
            background: Color(hex: "0D0D0D"), backgroundElevated: Color(hex: "1A1A1A"),
            backgroundCard: Color(hex: "241A1A")
        )
    }

    static let desktopOrder: [ThemePreset] = [.white, .crimson, .ocean, .violet, .emerald, .amber, .rose,
                                             .gold, .jade, .roseGold, .arcticBlue, .graphite]
}

extension NuvioPalette {
    /// Compose Color.lerp interpolates perceptually in Oklab. Convert once on
    /// an accent edit. No per-frame colour-space conversion or NSColor access.
    static func customDesktop(_ input: [String]) -> NuvioPalette? {
        let values = CustomThemeColors.validated(input)
        guard let first = values.first, let last = values.last else { return nil }
        let center = values[values.count / 2]
        let focus = values.max { DesktopRGB($0).luminance < DesktopRGB($1).luminance } ?? center
        let accent = DesktopRGB(center)
        let gradient = first == last && first == center ? [center] : values
        return NuvioPalette(
            secondary: Color(hex: center), secondaryVariant: Color(hex: last),
            accentGradient: gradient.map { Color(hex: $0) }, nativeAccentHex: "#" + focus,
            onSecondary: accent.foreground, onSecondaryVariant: DesktopRGB(last).foreground,
            focusRing: Color(hex: focus), focusBackground: accent.surface("242424", tint: 0.18),
            background: accent.surface("0C0D0F", tint: 0.025),
            backgroundElevated: accent.surface("17191D", tint: 0.045),
            backgroundCard: accent.surface("20242A", tint: 0.06)
        )
    }
}

private struct DesktopRGB {
    let r: Double
    let g: Double
    let b: Double

    init(_ hex: String) {
        let bytes = UInt32(hex, radix: 16) ?? 0
        func linear(_ component: UInt32) -> Double {
            let s = Double(component & 255) / 255
            return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        r = linear(bytes >> 16)
        g = linear(bytes >> 8)
        b = linear(bytes)
    }

    var luminance: Double { r * 0.2126 + g * 0.7152 + b * 0.0722 }
    var foreground: Color { luminance > 0.179 ? .black : .white }

    /// A linear interpolation of Oklab is also linear in its cube-root LMS
    /// intermediate, so the two cancelling matrix transforms can be elided.
    private var lms: SIMD3<Double> {
        SIMD3(
            cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b),
            cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b),
            cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        )
    }

    func surface(_ hex: String, tint: Double) -> Color {
        let blend = DesktopRGB(hex).lms * (1 - tint) + lms * tint
        let v = blend * blend * blend
        func encode(_ c: Double) -> Double {
            let linear = max(0, min(1, c))
            return linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
        }
        return Color(.sRGB,
            red: encode(4.0767416621 * v.x - 3.3077115913 * v.y + 0.2309699292 * v.z),
            green: encode(-1.2684380046 * v.x + 2.6097574011 * v.y - 0.3413193965 * v.z),
            blue: encode(-0.0041960863 * v.x - 0.7034186147 * v.y + 1.7076147010 * v.z))
    }
}

enum NuvioDesktop {
    static func scale(width: CGFloat, height: CGFloat) -> CGFloat {
        min(1.18, max(1, min(width / 1280, height / 820)))
    }

    static func font(_ size: CGFloat, _ weight: JBSWeight = .regular) -> Font {
        .custom(weight.postScriptName, fixedSize: size * 1.08)
    }

    static func tween(_ milliseconds: Int, reduced: Bool = false) -> Animation? {
        reduced ? nil : .timingCurve(0.4, 0, 0.2, 1, duration: Double(milliseconds) / 1_000)
    }

    static func standard(_ milliseconds: Int, reduced: Bool = false) -> Animation? {
        reduced ? nil : .timingCurve(0.2, 0, 0, 1, duration: Double(milliseconds) / 1_000)
    }
}
