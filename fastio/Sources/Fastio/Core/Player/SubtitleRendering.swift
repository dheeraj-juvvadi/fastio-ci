import CoreGraphics
import CoreText
import CryptoKit
import Foundation

/// Keep the OpenType typographic family (name ID 16) and the older family
/// (ID 1). The latter can include a weight or width omitted by Core Text.
struct SubtitleFontNames: Equatable, Sendable {
    let family: String
    let legacyFamily: String?

    static func parse(_ table: Data) -> Self? {
        guard (6...1_048_576).contains(table.count) else { return nil }
        let bytes = [UInt8](table)
        func word(_ at: Int) -> Int { Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
        let count = word(2), base = word(4)
        guard word(0) <= 1, base >= 6 + count * 12, base <= bytes.count else { return nil }
        var names: [Int: (priority: Int, value: String)] = [:]
        for i in 0..<count {
            let offset = 6 + i * 12
            let platform = word(offset), encoding = word(offset + 2)
            let language = word(offset + 4), id = word(offset + 6)
            let length = word(offset + 8), start = base + word(offset + 10)
            guard id == 16 || id == 1, (1...1024).contains(length), start + length <= bytes.count else { continue }
            let format: String.Encoding, priority: Int
            switch platform {
            case 3 where [0, 1, 10].contains(encoding):
                format = .utf16BigEndian
                priority = language == 0x0409 ? 4 : 2
            case 0:
                format = .utf16BigEndian
                priority = 3
            case 1 where encoding == 0:
                format = .macOSRoman
                priority = 1
            default: continue
            }
            guard priority > (names[id]?.priority ?? 0),
                  let value = String(bytes: bytes[start..<(start + length)], encoding: format)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty, value.rangeOfCharacter(from: .controlCharacters) == nil else { continue }
            names[id] = (priority, value)
        }
        guard let family = names[16]?.value ?? names[1]?.value else { return nil }
        return Self(family: family, legacyFamily: names[1]?.value)
    }
}

struct ImportedSubtitleFont: Equatable, Identifiable, Sendable {
    let file: URL
    let names: SubtitleFontNames
    let displayName: String
    var id: String { file.deletingLastPathComponent().lastPathComponent }

    static func matching(_ saved: String?, among fonts: [Self]) -> Self? {
        guard let key = saved?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        func matches(_ name: String?) -> Bool { name?.caseInsensitiveCompare(key) == .orderedSame }
        // Prefer a stable file identity across the entire collection before
        // consulting names. Two imported faces may share a family.
        return fonts.first { $0.id == key }
            ?? fonts.first { matches($0.names.family) }
            ?? fonts.first { matches($0.names.legacyFamily) }
    }

    struct Property: Equatable, Sendable {
        let name: String
        let value: String
    }

    /// libass reads every file in sub-fonts-dir. Unload the previous private
    /// directory before selecting the next one, even for equal family names.
    /// Leave sid, secondary-sid, visibility, delay and the OSC font untouched.
    static func reload(from old: Self?, to next: Self?) -> [Property] {
        guard old != next else { return [] }
        var changes: [Property] = []
        if old != nil {
            changes.append(Property(name: "sub-font", value: "sans-serif"))
            changes.append(Property(name: "sub-fonts-dir", value: ""))
        }
        if let next {
            changes.append(Property(name: "sub-fonts-dir", value: next.file.deletingLastPathComponent().path))
            changes.append(Property(name: "sub-font", value: next.names.family))
        }
        return changes
    }

    static func apply(from old: Self?, to next: Self?, write: (Property) -> Bool) -> Bool {
        for change in reload(from: old, to: next) {
            guard write(change) else {
                for restore in reload(from: next, to: old) { _ = write(restore) }
                return false
            }
        }
        return true
    }
}

/// Store imports in profile-local, single-face directories. Never point
/// libass at the user's Downloads directory or register a font system-wide.
struct SubtitleFontLibrary: Sendable {
    let root: URL

    init(profile: UUID, directory: URL = StoreLocation.directory) {
        root = directory.appendingPathComponent("SubtitleFonts", isDirectory: true)
            .appendingPathComponent(profile.uuidString, isDirectory: true)
    }

    private static let extensions = ["ttf", "otf"]
    private static let limit = 32 * 1024 * 1024

    private static func read(_ url: URL) throws -> (Data, SubtitleFontNames, String) {
        guard url.isFileURL, extensions.contains(url.pathExtension.lowercased()),
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
              (1...limit).contains(size) else { throw CocoaError(.fileReadCorruptFile) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: size + 1), data.count == size,
              let provider = CGDataProvider(data: data as CFData), let face = CGFont(provider) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let font = CTFontCreateWithGraphicsFont(face, 12, nil, nil)
        guard let table = CTFontCopyTable(font, 0x6e616d65, CTFontTableOptions(rawValue: 0)),
              let names = SubtitleFontNames.parse(table as Data) else { throw CocoaError(.fileReadCorruptFile) }
        return (data, names, CTFontCopyFullName(font) as String)
    }

    func importFont(_ url: URL) throws -> ImportedSubtitleFont {
        let (data, names, displayName) = try Self.read(url)
        let identity = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let folder = root.appendingPathComponent(identity, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("face." + url.pathExtension.lowercased())
        try data.write(to: file, options: .atomic)
        return ImportedSubtitleFont(file: file, names: names, displayName: displayName)
    }

    func available() -> [ImportedSubtitleFont] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)) ?? []
        var fonts: [ImportedSubtitleFont] = []
        for folder in folders {
            guard !Task.isCancelled, folder.lastPathComponent.count == 64,
                  folder.lastPathComponent.allSatisfy(\.isHexDigit),
                  let info = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  info.isDirectory == true, info.isSymbolicLink != true else { continue }
            for ext in Self.extensions {
                let file = folder.appendingPathComponent("face." + ext)
                guard let (_, names, label) = try? Self.read(file) else { continue }
                fonts.append(ImportedSubtitleFont(file: file, names: names, displayName: label))
                break
            }
        }
        return fonts.sorted { ($0.displayName, $0.id) < ($1.displayName, $1.id) }
    }
}

/// Subtitle drop shadow and ASS/SSA opt-in styling from NuvioDesktop 0.1.44
/// (`SubtitleAppearance.kt`, `NativePlayerController.toMpvSubtitleShadow`).
///
/// mpv 0.41 aliases `sub-shadow-color` to `sub-back-color`, so the shadow
/// colour is written through `sub-back-color`. With the shadow off nothing here
/// changes the player options Fastio already sets.
enum SubtitleRendering {
    static let shadowOpacities = 0...100
    static let shadowSizes = 1...8
    /// Nuvio `OUTLINED_SHADOW_OPACITY_SCALE`: an outlined glyph without a
    /// background box gets a lighter shadow.
    static let outlinedShadowOpacityScale = 0.47

    struct Shadow: Equatable, Sendable {
        let color: String
        let offset: Double
        let blur: Double
        let outlineColor: String
        let outlineSize: Double
    }

    /// Nil while the drop shadow is off.
    static func shadow(for style: SubtitleStyle) -> Shadow? {
        guard style.shadowEnabled else { return nil }
        let outlineSize = style.outlineEnabled ? max(0, style.outlineWidth) : 0
        let outlineColor = color(style.outlineColorHex, alpha: 255)
        let size = Double(min(shadowSizes.upperBound, max(shadowSizes.lowerBound, style.shadowSize)))
        let opacity = min(shadowOpacities.upperBound, max(shadowOpacities.lowerBound, style.shadowOpacity))
        // Without a background the shadow is softened. An unoutlined glyph
        // then gets a clear 1 px border so the blur never softens the fill.
        let softened = !style.backgroundEnabled || style.backgroundOpacity <= 0
        let glyphGuard = softened && outlineSize == 0
        let scale = softened && !glyphGuard ? outlinedShadowOpacityScale : 1
        // Kotlin integer arithmetic first, as upstream.
        let alpha = min(255, max(0, Int((Double(opacity * 255 / 100) * scale).rounded())))
        return Shadow(
            color: String(format: "#%02X000000", alpha),
            offset: size,
            blur: softened ? min(4, max(1.5, size * 0.5 + 1)) : 0,
            outlineColor: glyphGuard ? "#00000000" : outlineColor,
            outlineSize: glyphGuard ? 1 : outlineSize
        )
    }

    /// `SubtitleRendering.assOverride`. Opting in forces Fastio's style onto
    /// ASS/SSA; otherwise mpv's default `scale` keeps the script's styling and
    /// only applies the chosen size, so no option is written.
    static func assOverride(for style: SubtitleStyle) -> String? {
        style.customizeASS ? "force" : nil
    }

    /// Per-track settings for PlayerScreenRuntimeTrackActions. The OSC accepts
    /// only these positions and colours, never option names from a message.
    static func profiles(_ settings: PlaybackSettings) -> String {
        let ass = settings.effectiveASSStyle
        func profile(_ style: SubtitleStyle) -> String {
            func number(_ v: Double, _ range: ClosedRange<Double>) -> String {
                let safe = min(range.upperBound, max(range.lowerBound, v.isFinite ? v : 0))
                return String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), safe)
            }
            func ink(_ text: String, fallback: String) -> String {
                guard text.count == 9, text.first == "#", text.dropFirst().utf8.allSatisfy({
                    (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                }) else { return fallback }
                return text
            }
            let shadow = shadow(for: style)
            let opacity = style.backgroundOpacity.isFinite ? min(1, max(0, style.backgroundOpacity)) : 0
            let alpha = style.backgroundEnabled ? Int((opacity * 255).rounded()) : 0
            let outline = shadow?.outlineColor ?? color(style.outlineColorHex, alpha: 255)
            return [
                number(Double(style.fontSize) / 100, 0.5...2),
                ink(color(style.textColorHex, alpha: 255), fallback: "#FFFFFFFF"),
                shadow?.color ?? color("#000000", alpha: alpha),
                number(shadow?.outlineSize ?? (style.outlineEnabled ? style.outlineWidth : 0), 0...4),
                ink(outline, fallback: "#FF000000"),
                number(shadow?.offset ?? 0, 0...8), number(shadow?.blur ?? 0, 0...4),
                number((100 - style.bottomOffset / 2).rounded(), 0...100),
                number(style.delaySeconds, -10...10), style.customizeASS ? "force" : "scale"
            ].joined(separator: "|")
        }
        return profile(settings.subtitleStyle) + "\n" + profile(ass)
    }

    static func applyingSize(_ payload: String, to settings: PlaybackSettings) -> PlaybackSettings? {
        let fields = payload.split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 3 || fields.count == 4, let scale = Double(fields[0]),
              scale.isFinite, (0.5...2).contains(scale) else { return nil }
        let size = Int((scale * 100).rounded())
        var updated = settings
        if fields.count == 4 {
            guard fields[3] == "ass" else { return nil }
            var style = updated.effectiveASSStyle
            guard style.fontSize != size else { return nil }
            style.fontSize = size
            updated.assSubtitleStyle = style
        } else {
            guard updated.subtitleStyle.fontSize != size else { return nil }
            if updated.assSubtitleStyle == nil { updated.assSubtitleStyle = updated.subtitleStyle }
            updated.subtitleStyle.fontSize = size
        }
        return updated
    }

    @MainActor static func persistSize(_ payload: String, profileID: UUID?) {
        guard let profileID, Settings.shared.activeProfileID == profileID,
              let updated = applyingSize(payload, to: Settings.shared.playback) else { return }
        Settings.shared.playback = updated
    }

    /// `#AARRGGBB` for mpv from `#RRGGBB`.
    static func color(_ hex: String, alpha: Int) -> String {
        let clean = hex.replacingOccurrences(of: "#", with: "").uppercased()
            .padding(toLength: 6, withPad: "0", startingAt: 0)
        return String(format: "#%02X%@", min(255, max(0, alpha)), String(clean.prefix(6)))
    }
}
