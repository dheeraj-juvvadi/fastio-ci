import SwiftUI

/// Preferences disappear with the destination. Each retained tab consumes
/// its own preference so a hidden navigation stack cannot hide another rail.
struct NuvioDestinationKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let next = nextValue()
        value = value || next
    }
}

extension View {
    func nuvioImmersivePage(_ presented: Bool = true) -> some View {
        preference(key: NuvioDestinationKey.self, value: presented)
    }
}

private struct NuvioReturnTabKey: EnvironmentKey {
    static let defaultValue: AppTab = .library
}

private struct NuvioBrowseGridKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var nuvioReturnTab: AppTab {
        get { self[NuvioReturnTabKey.self] }
        set { self[NuvioReturnTabKey.self] = newValue }
    }
    var nuvioBrowseGrid: Bool {
        get { self[NuvioBrowseGridKey.self] }
        set { self[NuvioBrowseGridKey.self] = newValue }
    }
}

extension AppTab {
    var isNuvioUtility: Bool { self == .downloads || self == .party }
}

struct NuvioDestinations: Equatable {
    private(set) var expanded: Set<AppTab> = []
    private(set) var returnTab: AppTab = .library

    mutating func setExpanded(_ active: Bool, on tab: AppTab) {
        if active { expanded.insert(tab) } else { expanded.remove(tab) }
    }

    mutating func leaving(_ previous: AppTab, for next: AppTab) {
        if next.isNuvioUtility, !previous.isNuvioUtility { returnTab = previous }
    }

    func hidesNavigation(on tab: AppTab, nuvio: Bool) -> Bool {
        nuvio && (tab.isNuvioUtility || expanded.contains(tab))
    }
}

/// Match the source's 30 × 16 dp badge. Fall back to an accessible label in
/// the resource-free build used by source-only tests.
struct NuvioIMDbBadge: View {
    let scale: CGFloat
    private static let mark = FontRegistrar.bundledResourceURL("rating_imdb", ext: "png")
        .flatMap(NSImage.init(contentsOf:))

    var body: some View {
        Group {
            if let image = Self.mark {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Text("IMDb").font(NuvioDesktop.font(11 * scale, .bold)).foregroundStyle(.black)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(hex: "F5C518"), in: RoundedRectangle(cornerRadius: 3 * scale))
            }
        }
        .frame(width: 30 * scale, height: 16 * scale)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("IMDb")
    }
}
