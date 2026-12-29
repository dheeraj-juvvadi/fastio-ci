// CustomThemeEditor.kt, CustomThemePreview.kt and ThemeColorPicker.kt.
// SwiftUI adaptation by Fastio, 2026-12-21. See Notices/NuvioDesktop.
import AppKit
import SwiftUI

struct NuvioColorDraft: Equatable {
    static let defaults = ["B75AFF", "EC70A9", "FFB37A"]
    static let swatches = ["FF6B6B", "FFB37A", "FFD45C", "22D37C", "4DE3FF", "3185F5", "B75AFF", "EC70A9", "FFFFFF"]
    private(set) var values: [String]
    private(set) var gradient: Bool
    private(set) var selected: Int
    private(set) var hex: String
    private(set) var hue: Double = 0
    private(set) var saturation: Double = 0
    private(set) var brightness: Double = 0

    init(initial: [String]) {
        let valid = CustomThemeColors.validated(initial)
        let multicolor = valid.count == 3 && Set(valid).count > 1
        values = multicolor ? valid : [Self.defaults[0], valid.first ?? Self.defaults[1], Self.defaults[2]]
        gradient = multicolor
        selected = multicolor ? 0 : 1
        hex = "#" + values[selected]
        updateComponents()
    }

    var output: [String] { gradient ? values : [values[1]] }
    var isValid: Bool { Self.parse(hex) != nil }

    static func parse(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") { value.removeFirst() }
        return CustomThemeColors.validated([value]).first
    }

    mutating func setGradient(_ enabled: Bool) {
        guard enabled != gradient else { return }
        gradient = enabled
        select(enabled ? 0 : 1)
    }

    mutating func select(_ index: Int) {
        guard values.indices.contains(index) else { return }
        selected = index
        hex = "#" + values[index]
        updateComponents()
    }

    mutating func setHex(_ next: String) {
        guard next != hex else { return }
        hex = next
        if let color = Self.parse(next) {
            values[selected] = color
            updateComponents()
        }
    }

    mutating func adjust(hue h: Double? = nil, saturation s: Double? = nil, brightness b: Double? = nil) {
        if let h { hue = max(0, min(359, h)) }
        if let s { saturation = max(0, min(1, s)) }
        if let b { brightness = max(0, min(1, b)) }
        let rgb = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        let converted = NSColor(hue: hue / 360, saturation: saturation, brightness: brightness, alpha: 1)
            .usingColorSpace(.sRGB) ?? rgb
        func byte(_ component: CGFloat) -> Int { min(255, max(0, Int((component * 255).rounded()))) }
        let code = String(format: "%02X%02X%02X", byte(converted.redComponent), byte(converted.greenComponent), byte(converted.blueComponent))
        values[selected] = code
        hex = "#" + code
    }

    private mutating func updateComponents() {
        guard let rgb = UInt32(values[selected], radix: 16) else { return }
        func component(_ shift: Int) -> CGFloat { CGFloat((rgb >> shift) & 255) / 255 }
        let color = NSColor(srgbRed: component(16), green: component(8), blue: component(0), alpha: 1)
        hue = min(359, color.hueComponent * 360)
        saturation = color.saturationComponent
        brightness = color.brightnessComponent
    }
}

struct NuvioCustomTheme: View {
    @State private var draft: NuvioColorDraft
    let save: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.settingsContentWidth) private var contentWidth
    @FocusState private var focusedChannel: String?

    init(initial: [String], save: @escaping ([String]) -> Void) {
        _draft = State(initialValue: NuvioColorDraft(initial: initial))
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.gradient ? "Your custom gradient" : "Your custom color")
                .font(NuvioDesktop.font(18, .semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    NuvioPresetFlow {
                        mode(true, title: "Gradient")
                        mode(false, title: "Single color")
                    }
                    Text(draft.gradient ? "Choose three colors for your theme. Select a color to edit it." : "Choose a color for your theme.")
                        .foregroundStyle(Theme.ink2)
                    preview
                    if draft.gradient { stops }
                    picker
                    hexField
                }
                .padding(.horizontal, 2)
            }
            HStack(spacing: 12) {
                Button("Cancel") { dismiss() }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction).padding(.horizontal, 12)
                Button {
                    guard draft.isValid else { return }
                    save(draft.output)
                    dismiss()
                } label: {
                    Text(NuvioText.string("Save theme")).font(NuvioDesktop.font(15, .semibold))
                        .foregroundStyle(Theme.palette.onSecondary)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Theme.accentFill, in: RoundedRectangle(cornerRadius: 16))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).keyboardShortcut(.defaultAction).disabled(!draft.isValid)
                .opacity(draft.isValid ? 1 : 0.38)
            }
        }
        .font(NuvioDesktop.font(14)).padding(20)
        .frame(width: min(540, max(308, contentWidth)), height: 578)
        .foregroundStyle(Theme.ink).background(Theme.surface).preferredColorScheme(.dark)
    }

    private func mode(_ enabled: Bool, title: String) -> some View {
        NuvioChoiceChip(label: title, selected: draft.gradient == enabled) { draft.setGradient(enabled) }
    }

    private var preview: some View {
        let palette = NuvioPalette.customDesktop(draft.output) ?? Theme.palette
        let brush = LinearGradient(colors: palette.accentGradient, startPoint: .topLeading, endPoint: .bottomTrailing)
        return VStack(alignment: .leading, spacing: 12) {
            Text(NuvioText.string("Preview")).font(NuvioDesktop.font(12, .semibold)).foregroundStyle(Theme.ink2)
            HStack(spacing: 12) {
                Text(NuvioText.string("Continue Watching")).font(NuvioDesktop.font(15, .semibold))
                    .foregroundStyle(Theme.ink)
                Spacer(minLength: 0)
                Image(systemName: "play.fill").font(.system(size: 14))
                    .foregroundStyle(palette.onSecondary).frame(width: 34, height: 34)
                    .background(brush, in: Circle()).accessibilityHidden(true)
            }
            Capsule().fill(palette.backgroundCard).frame(height: 5)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule().fill(brush).frame(width: proxy.size.width * 0.62)
                    }
                }.accessibilityHidden(true)
        }
        .padding(18).background(palette.background, in: RoundedRectangle(cornerRadius: 24))
    }

    private var stops: some View {
        HStack(spacing: 8) {
            ForEach(0..<3, id: \.self) { index in
                Button { draft.select(index) } label: {
                    VStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 12).fill(Color(hex: draft.values[index])).frame(height: 36)
                        Text("Color \(index + 1)").font(NuvioDesktop.font(12))
                    }
                    .padding(8)
                    .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(draft.selected == index ? Theme.ink : Theme.border, lineWidth: 2) }
                }.buttonStyle(.plain).accessibilityAddTraits(draft.selected == index ? .isSelected : [])
            }
        }
    }

    private var picker: some View {
        VStack(spacing: 8) {
            NuvioPresetFlow {
                ForEach(NuvioColorDraft.swatches, id: \.self) { hex in
                    Button { draft.setHex("#" + hex) } label: {
                        Circle().fill(Color(hex: hex)).frame(width: 28, height: 28)
                            .frame(width: 36, height: 36)
                            .overlay { Circle().strokeBorder(draft.values[draft.selected] == hex ? Theme.ink : Theme.border, lineWidth: 2) }
                            .frame(width: 42, height: 42)
                    }
                    .buttonStyle(.plain).accessibilityLabel("#" + hex)
                    .accessibilityAddTraits(draft.values[draft.selected] == hex ? .isSelected : [])
                }
            }
            channel("Hue", value: draft.hue, upper: 359, unit: "°",
                    colors: (0...6).map { Color(hue: Double($0) / 6, saturation: 1, brightness: 1) }) { draft.adjust(hue: $0) }
            channel("Saturation", value: draft.saturation * 100, upper: 100, unit: "%",
                    colors: [.white, Color(hue: draft.hue / 360, saturation: 1, brightness: 1)]) { draft.adjust(saturation: $0 / 100) }
            channel("Brightness", value: draft.brightness * 100, upper: 100, unit: "%",
                    colors: [.black, Color(hue: draft.hue / 360, saturation: draft.saturation, brightness: 1)]) { draft.adjust(brightness: $0 / 100) }
        }
    }

    private func channel(_ title: String, value: Double, upper: Double, unit: String, colors: [Color],
                         set: @escaping (Double) -> Void) -> some View {
        VStack(spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.rounded()))\(unit)").font(NuvioDesktop.font(14, .semibold)).monospacedDigit().foregroundStyle(Theme.ink)
            }
            GeometryReader { geometry in
                let width = max(1, geometry.size.width - 18)
                Capsule().fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                    .frame(height: 10).padding(.horizontal, 9)
                    .frame(height: 28)
                    .overlay(alignment: .leading) {
                        Circle().fill(Theme.ink).frame(width: 18, height: 18)
                            .overlay { Circle().strokeBorder(Theme.canvas, lineWidth: 1) }
                            .fFocusRing(Circle(), isFocused: focusedChannel == title)
                            .offset(x: width * value / upper)
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                        set(min(upper, max(0, (drag.location.x - 9) / width * upper)))
                    })
            }
            .frame(height: 28)
            .focusable().focused($focusedChannel, equals: title).focusEffectDisabled()
            .onKeyPress(.leftArrow) { set(max(0, value.rounded() - 1)); return .handled }
            .onKeyPress(.rightArrow) { set(min(upper, value.rounded() + 1)); return .handled }
            .accessibilityRepresentation {
                Slider(value: Binding(get: { value }, set: set), in: 0...upper, step: 1) { Text(title) }
            }
        }
    }

    private var hexField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(NuvioText.string("Hex color")).font(NuvioDesktop.font(14, .semibold))
            TextField("#B75AFF", text: Binding(get: { draft.hex }, set: { draft.setHex($0) }))
                .textFieldStyle(.plain).padding(12)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel(NuvioText.string("Hex color"))
            if !draft.isValid {
                Text(NuvioText.string("Enter six characters (0–9, A–F), with or without #."))
                    .font(NuvioDesktop.font(13)).foregroundStyle(Theme.error)
            }
        }
    }
}
