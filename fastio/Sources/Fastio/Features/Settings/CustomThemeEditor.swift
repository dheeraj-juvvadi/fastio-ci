import SwiftUI

enum CustomThemeColors {
    static func validated(_ input: [String]) -> [String] {
        guard input.count == 1 || input.count == 3 else { return [] }
        let values = input.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
        return values.allSatisfy { $0.utf8.count == 6 && $0.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) } } ? values : []
    }
}

struct CustomThemeEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var stops: [Color]
    @State private var gradient: Bool
    let save: ([String]) -> Void

    init(initial: [String], save: @escaping ([String]) -> Void) {
        let saved = CustomThemeColors.validated(initial)
        let colors = saved.count == 3 ? saved : ["D9412A", saved.first ?? "F04A2F", "FFA67D"]
        _stops = State(initialValue: colors.map { Color(hex: $0) })
        _gradient = State(initialValue: saved.count == 3)
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Custom accent").font(.title.bold())
            Picker("Appearance", selection: $gradient) {
                Text("Single color").tag(false)
                Text("Gradient").tag(true)
            }.pickerStyle(.segmented)
            Capsule().fill(LinearGradient(colors: gradient ? stops : [stops[1]], startPoint: .leading, endPoint: .trailing))
                .frame(height: 12).accessibilityHidden(true)
            ForEach(gradient ? [0, 1, 2] : [1], id: \.self) { index in
                ColorPicker(gradient ? ["Start", "Middle", "End"][index] : "Color",
                            selection: $stops[index], supportsOpacity: false)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    let colors = (gradient ? stops : [stops[1]]).compactMap { color -> String? in
                        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return nil }
                        return String(format: "%02X%02X%02X", Int((rgb.redComponent * 255).rounded()),
                                      Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
                    }
                    let validated = CustomThemeColors.validated(colors)
                    guard !validated.isEmpty else { return }
                    save(validated)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 370)
    }
}
